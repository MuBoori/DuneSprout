"""Exercise the protected notification forms and actual worker on an owned cluster."""
from http.client import HTTPConnection
import importlib.util
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import time
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from account_commit_gate import owned_gate
import test_account_browser as native
import test_account_catalog as catalog
import test_account_wire as wire

cli, setup, queue_grants, event_grants, notice_grants, chrome = sys.argv[1:7]
cli, setup = str(Path(cli).resolve()), str(Path(setup).resolve())
binary = native.browser_binary(chrome)
if "--if-installed" in sys.argv[7:] and not chrome and (not binary or not importlib.util.find_spec("websocket")):
    print("Installed native notification gate omitted; run @test/notifications/browser with Chrome")
    sys.exit(0)
assert binary, "the notification browser gate needs a native Chrome/Chromium"
env, email, password = wire.owned_setup(cli, setup, "inbox@example.test")
other_email = "another@example.test"
other_password = secrets.token_urlsafe(32)
assert catalog.setup(other_email, other_password.encode())[0] == 0
for role in ("framework_producer", "framework_notice_app", "framework_worker", "framework_maintenance"):
    catalog.psql("ADMIN", f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
for path in [queue_grants, event_grants, notice_grants]:
    catalog.psql("MIGRATION", Path(path).read_text())

def uri(role):
    return "postgresql:///?" + urlencode({"host": os.environ["FRAMEWORK_TEST_SOCKET"],
                                         "dbname": "framework_test", "user": role})

worker_env = dict(env, FRAMEWORK_QUEUE_WORKER_DATABASE_URL=uri("framework_worker"))
psql = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h",
        os.environ["FRAMEWORK_TEST_SOCKET"], "-U", "framework_migrator", "-d", "framework_test"]
with wire.server("--accounts", "--port=0", env=env, exe=cli) as legacy:
    assert wire.request(legacy, "GET", "/account/inbox")[0] == 503
    assert wire.request(legacy, "GET", "/login")[0] == 303

def json_post(port, path, pair, value, *, same_origin=True, media="application/json",
              language=None, with_headers=False):
    headers = {"Content-Type": media}
    if language is not None:
        headers["Accept-Language"] = language
    if pair:
        headers["Cookie"] = "; ".join("fw-dev-" + key + "=" + val for key,val in pair.items())
    if same_origin:
        headers["Origin"] = f"http://127.0.0.1:{port}"
    connection = HTTPConnection("127.0.0.1", port, timeout=8)
    try:
        body = value if isinstance(value,bytes) else json.dumps(value).encode()
        connection.request("POST", path, body, headers)
        result = connection.getresponse()
        status, body = result.status, result.read()
        return (status, body, result.headers) if with_headers else (status, body)
    finally:
        connection.close()

def native_submit(browser, path, *, value=None, replacement=None):
    expression = """(() => {
      const forms = Array.from(document.forms).filter(f => new URL(f.action).pathname === %s);
      const selected = forms.find(f => %s === null || Array.from(f.elements).some(e => e.value === %s));
      if (!selected) throw Error('missing approved form');
      const replacement = %s;
      if (replacement !== null) selected.elements.namedItem('content').value = replacement;
      setTimeout(() => selected.requestSubmit(), 0);
    })()""" % (json.dumps(path), json.dumps(value), json.dumps(value), json.dumps(replacement))
    return browser.document(lambda: browser.script(expression))

def business_state():
    return catalog.psql("MIGRATION", """SELECT
      (SELECT row_to_json(g)::text FROM fw_job_gate g),
      (SELECT row_to_json(g)::text FROM fw_event_gate g),
      (SELECT count(*) FROM fw_jobs),
      (SELECT count(*) FROM fw_event_occurrences),
      (SELECT count(*) FROM fw_event_deliveries),
      (SELECT count(*) FROM fw_event_receipts),
      (SELECT count(*) FROM fw_notice_inbox)""")

def form_fields(browser, path):
    return browser.script("""Object.fromEntries(new FormData(Array.from(document.forms)
        .find(f => new URL(f.action).pathname === %s)).entries())""" % json.dumps(path))

def no_disclosure(headers, body, private):
    assert headers.get("Cache-Control") == "no-store"
    for secret in private:
        assert secret.encode() not in body and secret not in str(headers), "private value escaped its intended field"

catalog.psql("ADMIN", "ALTER ROLE framework_notice_app SET log_statement='all'")
server_log = Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent / "server.log"
with wire.server("--accounts", "--port=0", env=dict(env, FRAMEWORK_NOTICE_DATABASE_URL=uri("framework_notice_app")), exe=cli) as port:
    origin = f"http://127.0.0.1:{port}"
    page = "/account/inbox"
    assert wire.request(port, "GET", page)[0] == 403
    with native.chrome(binary) as browser:
        browser.navigate(origin+"/login")
        browser.submit({"email": email, "password": password})
        hops, body = browser.navigate(origin+page)
        assert len(hops) == 1 and hops[0][2]["status"] == 200
        assert b"No notifications on this page." in body
        assert browser.script("document.cookie") == ""
        stored = {cookie["name"].removeprefix("fw-dev-"):cookie["value"] for cookie in browser.cookies()}
        hostile_filter = '<img src=x onerror="alert(1)">'
        invalid = {"filter": hostile_filter, "before": "start", "_token": stored["csrf"]}
        for denied in [
            wire.request(port, "POST", page+"/page", pair=stored, form=invalid, origin=False),
            wire.request(port, "POST", page+"/page", pair=stored, form=dict(invalid, _token="A"*43)),
            wire.request(port, "POST", page+"/page", form=invalid),
        ]:
            assert wire.clean(denied, 403) == b"Forbidden"
        status, headers, retry = wire.request(port, "POST", page+"/page", pair=stored, form=invalid)
        assert status == 422 and headers.get_all("Set-Cookie") is None
        assert headers.get("Cache-Control") == "no-store" and headers.get("Referrer-Policy") == "same-origin"
        assert b"Choose all, unread, or read." in retry
        assert hostile_filter.encode() not in retry and stored["session"].encode() not in retry
        assert retry.count(stored["csrf"].encode()) == 1
        retry_form = wire.Form(retry)
        assert retry_form.forms == [("post", page+"/page")]
        assert dict(retry_form.fields) == {"filter": "", "before": "start", "_token": stored["csrf"]}
        hops, retry = browser.submit({"filter": hostile_filter})
        assert [hop[2]["status"] for hop in hops] == [422] and b"Choose all, unread, or read." in retry
        assert browser.script("document.querySelector('input[name=filter]').getAttribute('aria-invalid')") == "true"
        browser.command("Network.setExtraHTTPHeaders", headers={"Accept-Language": "en;q=0.4, fr-CA;q=0.9"})
        hops, french = browser.submit({"filter": hostile_filter})
        assert [hop[2]["status"] for hop in hops] == [422]
        assert "Choisissez « all », « unread » ou « read ».".encode() in french
        assert hostile_filter.encode() not in french
        browser.command("Network.setExtraHTTPHeaders", headers={"Accept-Language": "de-DE, ja;q=0.9"})
        hops, fallback = browser.submit({"filter": hostile_filter})
        assert [hop[2]["status"] for hop in hops] == [422] and b"Choose all, unread, or read." in fallback
        browser.command("Network.setExtraHTTPHeaders", headers={})
        hops, corrected = browser.submit({"filter": "unread"})
        assert [hop[2]["status"] for hop in hops] == [200] and b"No notifications on this page." in corrected
        fields = form_fields(browser, page+"/request")
        request_key = fields["request"]
        assert fields["content"] == "summary_ready" and re.fullmatch("[0-9a-f]{32}", request_key)
        assert fields["_token"] == stored["csrf"]
        criteria = {"filter":"unread","cursor":{"kind":"start"}}
        request = {"_token":stored["csrf"],"input":criteria}
        status, rendered = json_post(port,page+"/page",stored,request)
        assert status == 200 and b"No notifications on this page" in rendered, ("authenticated JSON page",status)
        assert json_post(port,page+"/page",None,request)[0] == 403
        assert json_post(port,page+"/page",stored,request,same_origin=False)[0] == 403
        assert json_post(port,page+"/page",stored,dict(request,_token="A"*43))[0] == 403
        invalid_json = dict(request, input=dict(criteria, filter="not-a-filter"))
        for languages, selected, detail in [
            ("en;q=0.1, fr-CA;q=0.9", "fr", "Choisissez « all », « unread » ou « read »."),
            ("pt-BR, de;q=0.8", "en", "Choose all, unread, or read."),
        ]:
            status, body, headers = json_post(port, page+"/page", stored, invalid_json,
                                              language=languages, with_headers=True)
            assert status == 422 and headers["Content-Type"] == "application/vnd.api+json"
            assert headers["Content-Language"] == selected and headers["Vary"] == "Accept-Language"
            assert headers.get_all("Set-Cookie") is None
            assert json.loads(body) == {"errors": [{"status": "422", "code": "invalid_choice",
                                                   "detail": detail, "source": {"pointer": "/filter"}}]}
            no_disclosure(headers, body, ["not-a-filter", stored["session"], stored["csrf"]])
        denied = dict(invalid_json, _token="A"*43)
        invalid_status, invalid_body, invalid_headers = json_post(
            port, page+"/page", stored, denied, language="fr", with_headers=True)
        assert (invalid_status, invalid_body, invalid_headers["Content-Language"]) == (403, b"Forbidden", None)
        for invalid_choice in ("Unread", 1, None):
            status, body = json_post(port,page+"/page",stored,dict(request,input=dict(criteria,filter=invalid_choice)))
            assert status == 422 and stored["csrf"].encode() not in body
        assert json_post(port,page+"/page",stored,dict(request,input=dict(criteria,recipient=2)))[0] == 422
        assert json_post(port,page+"/page",stored,dict(request,input=dict(criteria,cursor={"kind":"before"})))[0] == 422
        assert json_post(port,page+"/page",stored,request,media="text/plain")[0] == 422
        assert json_post(port,page+"/read",stored,request)[0] == 422
        assert json_post(port,page+"/page",stored,b" " * 4097)[0] == 413
        for extras in [dict(fields, recipient_id="2"), dict(fields, _token="A"*43)]:
            assert wire.request(port, "POST", page+"/request", pair=stored, form=extras)[0] in (403,422)
        assert wire.request(port, "POST", page+"/request", pair=stored, form=fields, origin=False)[0] == 403
        preview = page+"/preview"
        malformed = dict(fields, content="unsupported")
        assert form_fields(browser, preview) == fields
        assert wire.request(port, "POST", preview, form=fields)[0] == 403
        assert wire.request(port, "POST", preview, pair=stored, form=fields, origin=False)[0] == 403
        assert wire.request(port, "POST", preview, pair=stored, form=dict(fields, _token="A"*43))[0] == 403
        invalid = wire.request(port, "POST", preview, pair=stored, form=malformed)
        assert invalid[0] == 422 and b"Choose summary or announcement." in invalid[2], "missing authored preview field feedback"
        assert invalid[1].get("Cache-Control") == "no-store" and invalid[1].get_all("Set-Cookie") is None
        no_disclosure(invalid[1], invalid[2], ["unsupported", request_key, stored["session"], stored["csrf"]])
        missing = wire.request(port, "POST", preview, pair=stored, form={"_token": fields["_token"]})
        assert missing[0] == 422 and b"Return to the inbox to start a new request." in missing[2]
        assert b"Choose summary or announcement." in missing[2]
        forbidden = wire.request(port, "POST", preview, pair=stored, form=dict(malformed, _token="A"*43))
        assert forbidden[0] == 403 and forbidden[2] == b"Forbidden"
        unknown = wire.request(port, "POST", preview, pair=stored, form=dict(malformed, private_field="hidden"))
        assert unknown[0] == 422 and unknown[2] == b"Invalid input"
        assert wire.request(port, "POST", page+"/request", pair=stored, form=malformed)[2] == b"Invalid input"
        assert wire.request(port, "POST", page+"/request", pair=stored, form=malformed)[0] == 422
        before_preview = business_state()
        preview_status, preview_headers, preview_body = wire.request(port, "POST", preview, pair=stored, form=fields)
        assert preview_status == 200 and b"Request input is valid." in preview_body
        assert preview_headers.get("Cache-Control") == "no-store"
        assert preview_headers.get_all("Set-Cookie") is None
        no_disclosure(preview_headers, preview_body, [request_key, email, password, stored["session"], stored["csrf"]])
        hops, preview_body = native_submit(browser, preview, value="summary_ready")
        assert [hop[2]["status"] for hop in hops] == [200] and b"Request input is valid." in preview_body
        browser.navigate(origin+page)
        hops, bad_page = native_submit(browser, preview, value="summary_ready", replacement="<private-value>")
        assert [hop[2]["status"] for hop in hops] == [422]
        assert b"Choose summary or announcement." in bad_page and b"private-value" not in bad_page
        assert browser.script("document.querySelector('a[href=\"/account/inbox\"]') !== null")
        assert business_state() == before_preview
        browser.navigate(origin+page)
        fields = form_fields(browser, page+"/request")
        request_key = fields["request"]
        assert form_fields(browser, preview) == fields
        assert catalog.psql("MIGRATION", "SELECT count(*) FROM fw_notice_inbox") == "0"
        original = wire.request(port, "POST", page+"/status", pair=stored, form=fields)
        assert original[0] == 200 and b"has not been observed" in original[2]
        hops, body = native_submit(browser, page+"/request", value="summary_ready")
        assert [hop[2]["status"] for hop in hops] == [303,200] and browser.script("location.pathname") == page
        accepted = wire.request(port, "POST", page+"/status", pair=stored, form=fields)
        assert accepted[0] == 200 and b"was accepted" in accepted[2]
        no_disclosure(accepted[1], accepted[2], [request_key, email, password, stored["session"], stored["csrf"]])
        assert wire.request(port, "POST", page+"/request", pair=stored, form=fields)[0] == 303
        unchanged = business_state()
        conflict = dict(fields, content="announcement_available")
        with subprocess.Popen(psql, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as locker:
            locker.stdin.write("BEGIN; SELECT 1 FROM fw_job_gate FOR UPDATE; SELECT 1 FROM fw_event_gate FOR UPDATE;\n")
            locker.stdin.flush()
            try:
                assert locker.stdout.readline().strip() == locker.stdout.readline().strip() == "1"
                assert wire.request(port, "POST", preview, pair=stored, form=fields)[0] == 200
                assert wire.request(port, "POST", preview, pair=stored, form=conflict)[0] == 409
            finally:
                locker.communicate("ROLLBACK;\n", timeout=5)
        assert wire.request(port, "POST", page+"/request", pair=stored, form=conflict)[0] == 409
        assert business_state() == unchanged
        work = subprocess.run([cli, "queue:work", "--max-jobs", "1", "--max-seconds", "3", "--json"],
                              env=worker_env, text=True, capture_output=True, timeout=10, check=True)
        assert not work.stderr and json.loads(work.stdout)["data"]["succeeded"] == 1
        assert all(secret not in work.stdout for secret in [request_key,email,password,stored["session"],stored["csrf"]])
        _, body = browser.navigate(origin+page)
        assert b"Unread: Your summary is ready" in body
        public = form_fields(browser,page+"/read")["id"]
        before = dict(request,input=dict(criteria,cursor={"kind":"before","id":public}))
        before_status, before_page = json_post(port,page+"/page",stored,before)
        assert before_status == 200 and b"No notifications on this page" in before_page
        assert re.fullmatch("[A-Za-z0-9_-]{43}", public) and public != stored["csrf"]
        assert catalog.psql("MIGRATION","SELECT count(*) FROM fw_event_receipts") == "1"
        # A second real authenticated account gets the same response to another
        # owner's opaque ID and a missing ID, including when attempting a mark.
        anon = wire.pair_redirect(wire.request(port, "GET", "/login"), "/login")
        other = wire.pair_redirect(wire.request(port, "POST", "/login", pair=anon,
            form={"email":other_email, "password":other_password, "_token":anon["csrf"]}), "/account")
        crossed = wire.request(port, "POST", preview, pair=other, form=dict(fields, content="unsupported"))
        assert crossed[0] == 403 and crossed[2] == b"Forbidden"
        own_preview = wire.request(port, "POST", preview, pair=other, form=dict(conflict, _token=other["csrf"]))
        assert own_preview[0] == 200 and b"Request input is valid." in own_preview[2]
        resource = page + "/resources"
        query = resource + "?fields%5Bnotices%5D=content,delivery&include=delivery&fields[deliveries]="
        assert wire.request(port, "GET", query)[0] == 403
        assert wire.request(port, "GET", query, pair=dict(stored, csrf=other["csrf"]))[0] == 403
        assert wire.request(port, "GET", query, pair=dict(other, csrf=stored["csrf"]))[0] == 403
        def inbox_reads_from(offset):
            with server_log.open("rb") as source:
                source.seek(offset)
                return sum(b"SELECT " in line and b"fw_notice_inbox" in line for line in source)
        before_refusal = server_log.stat().st_size
        bad_accept = "application/vnd.api+json;ext=\"https://example.test/unsupported\""
        for pair in (None, dict(stored, csrf=other["csrf"])):
            denied, denied_headers, denied_body = wire.request(port, "GET", query, pair=pair, accept=bad_accept)
            assert denied == 403 and denied_headers.get_all("Vary") is None and denied_body == b"Forbidden"
        refused, refused_headers, refused_body = wire.request(
            port, "GET", resource + "?include=invalid", pair=stored, accept=bad_accept)
        assert (refused, refused_headers["Vary"], refused_headers.get_all("Set-Cookie"), refused_body) == (
            406, "Accept", None, b"Not acceptable")
        assert inbox_reads_from(before_refusal) == 0
        code, headers, response = wire.request(port, "GET", query, pair=stored)
        assert (code, headers["Content-Type"], headers["Vary"], headers.get_all("Set-Cookie")) == (200, "application/vnd.api+json", "Accept", None)
        assert inbox_reads_from(before_refusal) == 1
        html_status, html_headers, _ = wire.request(port, "GET", page, pair=stored, accept="application/json")
        assert html_status == 200 and html_headers["Content-Type"].startswith("text/html")
        assert html_headers.get_all("Vary") is None
        no_disclosure(headers, response, [request_key, email, password, stored["session"], stored["csrf"]])
        owned = json.loads(response)
        assert owned == {"data": [{"type": "notices", "id": public, "attributes": {"content": "summary_ready"},
                                  "relationships": {"delivery": {"data": {"type": "deliveries", "id": public}}}}],
                         "included": [{"type": "deliveries", "id": public}]}
        def navigate_accept(value, target=query):
            def override(request, index):
                assert index == 0
                fields = [{"name": key, "value": item} for key, item in request["headers"].items()
                          if key.lower() != "accept"]
                return {"headers": [*fields, {"name": "Accept", "value": value}]}
            browser.command("Fetch.enable", patterns=[{"urlPattern": origin + resource + "*",
                                                        "resourceType": "Document"}])
            try:
                hops, body = browser.document(lambda: browser.script(
                    f"setTimeout(() => location.assign({json.dumps(origin+target)}), 0)"), follow=override)
                sent = [item for key,item in hops[0][1].items() if key.lower() == "accept"]
                assert sent == [value]
                return hops, body
            finally:
                browser.command("Fetch.disable")
        hops, refused_native = navigate_accept("application/json")
        assert [hop[2]["status"] for hop in hops] == [406] and b"Not acceptable" in refused_native
        hops, native_resource = navigate_accept("application/vnd.api+json")
        assert [hop[2]["status"] for hop in hops] == [200]
        assert json.loads(native_resource) == owned
        nested = resource + "?include=delivery.template&fields[notices]=delivery&fields[deliveries]=template"
        before_nested = server_log.stat().st_size
        invalid_nested = wire.request(port, "GET", nested + "&fields[notice-templates]=private", pair=stored)
        assert invalid_nested[0] == 400 and inbox_reads_from(before_nested) == 0
        hops, nested_body = navigate_accept("application/vnd.api+json", nested)
        assert [hop[2]["status"] for hop in hops] == [200] and inbox_reads_from(before_nested) == 1
        template = {"type": "notice-templates", "id": "summary_ready"}
        assert json.loads(nested_body) == {
            "data": [{"type": "notices", "id": public,
                      "relationships": {"delivery": {"data": {"type": "deliveries", "id": public}}}}],
            "included": [{"type": "deliveries", "id": public,
                          "relationships": {"template": {"data": template}}}, template],
        }
        assert wire.request(port, "GET", nested, pair=dict(other, csrf=stored["csrf"]))[0] == 403
        assert inbox_reads_from(before_nested) == 1
        foreign_nested = wire.request(port, "GET", nested, pair=other)
        assert foreign_nested[0] == 200 and json.loads(foreign_nested[2]) == {"data": [], "included": []}
        assert inbox_reads_from(before_nested) == 2
        browser.navigate(origin+page)
        foreign = wire.request(port, "GET", query, pair=other)
        assert foreign[0] == 200 and json.loads(foreign[2]) == {"data": [], "included": []}
        malformed = wire.request(port, "GET", resource + "?fields[notices]=request_id", pair=stored)
        assert malformed[0] == 400 and malformed[1]["Vary"] == "Accept" and b"request_id" not in malformed[2]
        for candidate in [public, "A"*43]:
            marked = wire.request(port,"POST",page+"/read",pair=other,form={"id":candidate,"_token":other["csrf"]})
            assert marked[0] == 303 and marked[1].get("location") == page and marked[2] == b""
        assert catalog.psql("MIGRATION","SELECT read_ms IS NULL FROM fw_notice_inbox") == "t"
        assert b"has not been observed" in wire.request(port,"POST",page+"/status",pair=other,
            form=dict(fields,_token=other["csrf"]))[2]
        assert wire.request(port, "POST", preview, pair=other, form=dict(conflict, _token=other["csrf"]))[0] == 200
        assert b"Unread: Your summary is ready" in json_post(port,page+"/page",stored,request)[1]
        assert b"No notifications on this page" in json_post(port,page+"/page",other,dict(request,_token=other["csrf"]))[1]
        assert wire.request(port, "POST", "/logout", pair=other, form={"_token": other["csrf"]})[0] == 303
        assert wire.request(port, "GET", query, pair=other, accept=bad_accept)[0] == 403
        assert wire.request(port, "GET", nested, pair=other)[0] == 403
        assert wire.request(port, "GET", query, pair=stored)[0] == 200
        assert catalog.psql("MIGRATION","SELECT read_ms IS NULL FROM fw_notice_inbox") == "t"
        hops,body = native_submit(browser,page+"/read")
        assert [hop[2]["status"] for hop in hops] == [303,200] and b"Read: Your summary is ready" in body
        _,body = native_submit(browser,page+"/page",value="unread")
        assert b"No notifications on this page" in body
        # Existing report tooling cannot interpret or reveal a notice even when
        # its private occurrence key is provided by the test observer.
        occurrence = catalog.psql("MIGRATION", "SELECT event_key FROM fw_event_occurrences")
        for command in ("event:publish", "event:status"):
            outcome = subprocess.run([cli,command,"--event-id",occurrence,"--mode","summary","--json"],
                env=dict(env,FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL=uri("framework_producer")),
                text=True,capture_output=True,timeout=10)
            assert outcome.returncode and json.loads(outcome.stdout)["error"]["code"] == "indeterminate"
            assert all(secret not in outcome.stdout+outcome.stderr for secret in (public,request_key,occurrence,email))
        catalog.psql("MIGRATION","UPDATE fw_jobs SET floor_ms=0,next_ms=604800000 WHERE NOT active")
        pruned = subprocess.check_output([cli,"queue:prune","--limit","1","--json"],
            env=dict(env,FRAMEWORK_QUEUE_MAINTENANCE_DATABASE_URL=uri("framework_maintenance")),text=True,timeout=10)
        assert json.loads(pruned)["data"]["pruned"] == 1
        assert wire.request(port,"POST",page+"/request",pair=stored,form=fields)[0] == 303
        assert b"was accepted" in wire.request(port,"POST",page+"/status",pair=stored,form=fields)[2]
        assert catalog.psql("MIGRATION","SELECT count(*) FROM fw_jobs") == "0"
        assert catalog.psql("MIGRATION","SELECT pruned_job_id = original_job_id FROM fw_event_deliveries") == "t"
        assert public not in browser.script("location.href") and request_key not in browser.script("location.href")
# Lose the acknowledgement of a real publication. The returned page must allow
# observation of that exact request without a second submission control.
new_key = secrets.token_hex(16)
lost_fields = dict(fields,request=new_key)
def proxied(user):
    return "postgresql:///?" + urlencode({"host": str(Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent / "ack"),
                                         "dbname": "framework_test", "user": user})
with subprocess.Popen(psql, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as locker:
    locker.stdin.write("BEGIN; SELECT pg_backend_pid() FROM fw_job_gate FOR UPDATE;\n")
    locker.stdin.flush()
    locker_pid = int(locker.stdout.readline())
    with owned_gate(connections=2) as gate, wire.server("--accounts","--port=0",env=dict(env,FRAMEWORK_NOTICE_DATABASE_URL=proxied("framework_notice_app"),
        FRAMEWORK_ACCOUNTS_DATABASE_URL=proxied("framework_account")),exe=cli) as ambiguous:
        with ThreadPoolExecutor(1) as clients:
            call = clients.submit(wire.request,ambiguous,"POST",page+"/request",pair=stored,form=lost_fields)
            deadline = time.monotonic()+5
            try:
                while catalog.psql("ADMIN",f"SELECT EXISTS (SELECT FROM pg_stat_activity WHERE usename='framework_notice_app' "
                                   f"AND {locker_pid}=ANY(pg_blocking_pids(pid)))") != "t":
                    assert time.monotonic()<deadline and not call.done(), "request did not reach batch admission"
                    time.sleep(.01)
                gate.armed.set()
                locker.stdin.write("ROLLBACK;\n")
                locker.stdin.flush()
                assert gate.confirmed.wait(timeout=5)
            finally:
                gate.release.set()
            code, headers, body = call.result()
            assert code == 200 and headers.get("cache-control") == "no-store", "missing check-only recovery document"
            assert body.count(b"<form ") == 1 and b'action="/account/inbox/status"' in body
            assert body.count(new_key.encode()) == body.count(stored["csrf"].encode()) == 1
            assert b'action="/account/inbox/request"' not in body and stored["session"].encode() not in body
            assert gate.selected == 1 and not gate.errors
    locker.communicate(timeout=4)
with ExitStack() as listeners:
    server_env = dict(env, FRAMEWORK_NOTICE_DATABASE_URL=uri("framework_notice_app"))
    def listen(binary):
        return listeners.enter_context(wire.server("--accounts", "--port=0", env=server_env, exe=binary))
    fresh = listen(cli)
    assert b"was accepted" in wire.request(fresh,"POST",page+"/status",pair=stored,form=lost_fields)[2]
    assert json.loads(wire.request(fresh, "GET", query, pair=stored)[2])["included"] == owned["included"]
    assert catalog.psql("MIGRATION","SELECT count(*) FROM fw_jobs") == "1"
    anon = wire.pair_redirect(wire.request(fresh, "GET", "/login"), "/login")
    other = wire.pair_redirect(wire.request(fresh, "POST", "/login", pair=anon,
        form={"email": other_email, "password": other_password, "_token": anon["csrf"]}), "/account")
    other_fields = dict(fields, content="announcement_available", _token=other["csrf"])
    assert wire.request(fresh, "POST", page+"/request", pair=other, form=other_fields)[0] == 303
    work = subprocess.run([cli, "queue:work", "--max-jobs", "2", "--max-seconds", "5", "--json"],
                          env=worker_env, text=True, capture_output=True, timeout=12, check=True)
    assert not work.stderr and json.loads(work.stdout)["data"]["succeeded"] == 2

    def owned_resource(pair, expected_contents):
        code, headers, body = wire.request(fresh, "GET", query, pair=pair)
        assert code == 200
        no_disclosure(headers, body, [email, other_email, request_key, new_key, pair["session"], pair["csrf"]])
        resource_doc = json.loads(body)
        assert sorted(item["attributes"]["content"] for item in resource_doc["data"]) == expected_contents
        primary = {item["id"] for item in resource_doc["data"]}
        assert primary == {receipt["id"] for receipt in resource_doc["included"]}
        assert primary == {item["relationships"]["delivery"]["data"]["id"] for item in resource_doc["data"]}
        code, headers, body = wire.request(fresh, "GET", nested, pair=pair)
        assert code == 200
        no_disclosure(headers, body, [email, other_email, request_key, new_key, pair["session"], pair["csrf"]])
        compound = json.loads(body)
        templates = {item["id"] for item in compound["included"] if item["type"] == "notice-templates"}
        deliveries = [item for item in compound["included"] if item["type"] == "deliveries"]
        assert templates == set(expected_contents) and len(compound["included"]) == len(deliveries) + len(templates)
        assert {item["id"] for item in compound["data"]} == {item["id"] for item in deliveries} == primary
        assert templates == {item["relationships"]["template"]["data"]["id"] for item in deliveries}
        return primary

    first_ids = owned_resource(stored, ["summary_ready", "summary_ready"])
    second_ids = owned_resource(other, ["announcement_available"])
    assert public in first_ids and first_ids.isdisjoint(second_ids)

    pages = resource + "/pages"
    selection = "fields[notices]=delivery&fields[deliveries]=template&fields[notice-templates]=&include=delivery.template"
    target = pages + "?page[size]=1&" + selection
    paged = fresh
    paged_cli = cli
    if "--paged-cli" in sys.argv[7:]:
        # The installed default manifest excludes this opt-in route.
        for pair in (None, stored):
            assert wire.request(fresh, "GET", target, pair=pair)[0] == 404
        paged_cli = str(Path(sys.argv[sys.argv.index("--paged-cli") + 1]).resolve())
        paged = listen(paged_cli)
    reverse = subprocess.run([paged_cli, "--fixture-inbox-page-link"], check=True,
                             capture_output=True, text=True, timeout=10).stdout.strip()
    assert reverse == pages + "?page%5Bnumber%5D=1&page%5Bsize%5D=16"
    before_paging_refusals = server_log.stat().st_size
    assert wire.request(paged, "GET", reverse)[0] == 403
    assert wire.request(paged, "GET", target)[0] == 403
    assert wire.request(paged, "GET", target, pair=dict(stored, csrf=other["csrf"]))[0] == 403
    assert wire.request(paged, "GET", target, pair=stored, accept=bad_accept)[0] == 406
    for invalid in ["page[size]=17", "page[number]=0", "page=2", "page[number]=2&page%5Bnumber%5D=3",
                    "page[number]=2&per_page=1", "include=delivery.template&fields[deliveries]="]:
        code, headers, body = wire.request(paged, "GET", pages + "?" + invalid, pair=stored)
        assert code == 400 and headers["Content-Type"] == "application/vnd.api+json"
        assert headers["Vary"] == "Accept" and "errors" in json.loads(body)
    assert wire.request(fresh, "GET", resource + "?page[number]=2", pair=stored)[0] == 400
    assert inbox_reads_from(before_paging_refusals) == 0

    for pair, expected in [(stored, first_ids), (other, second_ids)]:
        code, _, body = wire.request(paged, "GET", reverse, pair=pair)
        assert code == 200 and {row["id"] for row in json.loads(body)["data"]} == expected

    def fetched_page(pair, href, permitted):
        code, headers, body = wire.request(paged, "GET", href, pair=pair)
        assert (code, headers["Content-Type"], headers["Vary"], headers.get_all("Set-Cookie")) == (
            200, "application/vnd.api+json", "Accept", None)
        assert "no-store" in headers["Cache-Control"]
        no_disclosure(headers, body, [email, other_email, request_key, new_key, pair["session"], pair["csrf"]])
        doc = json.loads(body)
        ids = {item["id"] for item in doc["data"]}
        assert ids <= permitted and len(ids) <= 1
        if ids:
            identifier = next(iter(ids))
            item, = doc["data"]
            delivery, template = doc["included"]
            assert "attributes" not in item and item["relationships"] == {
                "delivery": {"data": {"type": "deliveries", "id": identifier}}}
            assert delivery == {"type": "deliveries", "id": identifier,
                                "relationships": {"template": {"data": template}}}
            assert template == {"type": "notice-templates", "id": template["id"]}
        else:
            assert doc["included"] == []
        return doc, ids

    canonical_selection = "&fields%5Bdeliveries%5D=template&fields%5Bnotice-templates%5D=&fields%5Bnotices%5D=delivery&include=delivery.template"
    first, a_first = fetched_page(stored, target, first_ids)
    assert len(a_first) == 1
    first_link = pages + "?page%5Bnumber%5D=1&page%5Bsize%5D=1" + canonical_selection
    next_link = pages + "?page%5Bnumber%5D=2&page%5Bsize%5D=1" + canonical_selection
    assert first["links"] == {"self": first_link, "first": first_link, "next": next_link}
    second, a_second = fetched_page(stored, first["links"]["next"], first_ids)
    assert a_second == first_ids - a_first
    assert second["links"] == {"self": next_link, "first": first_link, "prev": first_link}
    assert fetched_page(stored, second["links"]["prev"], first_ids) == (first, a_first)
    b_first, b_ids = fetched_page(other, target, second_ids)
    assert b_ids == second_ids and b_first["links"] == {"self": first_link, "first": first_link}
    b_empty, b_ids = fetched_page(other, first["links"]["next"], second_ids)
    assert b_ids == set() and b_empty["links"] == second["links"]

    assert wire.request(fresh, "POST", "/logout", pair=stored, form={"_token": stored["csrf"]})[0] == 303
    denied = wire.request(fresh, "GET", nested, pair=stored)
    assert denied[0] == 403 and all(owner_id.encode() not in denied[2] for owner_id in first_ids | second_ids)
    assert wire.request(paged, "GET", first["links"]["next"], pair=stored)[0] == 403
    assert owned_resource(other, ["announcement_available"]) == second_ids
    assert wire.request(fresh, "POST", "/logout", pair=other, form={"_token": other["csrf"]})[0] == 303
    assert wire.request(fresh, "GET", query, pair=other)[0] == 403
print("Withheld publication acknowledgement returned only the original request's authenticated check form")
print("Native authenticated request, current-status observation, worker receipt, foreign mark and filtered inbox verified")
print("Two populated owners returned disjoint JSON:API records, receipts and nested templates before revocation.")
print("A generated JSON:API next link retained nested sparse selection and resolved only against each owner's delivered rows.")
