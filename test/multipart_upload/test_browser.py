"""Select owned files and submit the typed form through native Chromium."""
import os
from pathlib import Path
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import test_account_browser as native
import test_account_wire as wire
from test_upload import accounts, server, storage_roots


def statuses(hops):
    return [hop[2]["status"] for hop in hops]


def file_select(browser, path):
    root = browser.command("DOM.getDocument")["root"]["nodeId"]
    node = browser.command("DOM.querySelector", nodeId=root,
                           selector='form input[type="file"][name="document"]')["nodeId"]
    assert node
    browser.command("DOM.setFileInputFiles", files=[str(path)], nodeId=node)
    assert browser.script("document.querySelector('input[type=file]').files.length") == 1


def load_upload(browser, origin):
    hops, body = browser.navigate(origin + "/upload")
    assert statuses(hops) == [200]
    assert b"Text document &lt;private&gt;" in body and b"<private>" not in body
    assert "content-security-policy:" in hops[0][3].lower()
    assert "form-action 'self'" in hops[0][3].lower()
    dom = browser.script("""(() => {
      const forms = [...document.forms];
      const form = forms[0];
      const file = form.querySelector('input[type=file]');
      const button = form.querySelector('button[type=submit]');
      const token = form.querySelectorAll('input[type=hidden][name=_token]');
      return [forms.length, form.method, new URL(form.action).pathname, form.enctype,
              form.querySelectorAll('input[type=file]').length, token.length,
              form.elements.length, token.length === 1 && token[0].value.length === 43,
              file.required, file.disabled, file.multiple, file.hasAttribute('value'),
              file.name, file.accept, button.hasAttribute('formaction'),
              button.hasAttribute('formenctype'), button.hasAttribute('formmethod')];
    })()""")
    assert dom == [1, "post", "/upload/create", "multipart/form-data", 1, 1, 3, True,
                   True, False, False, False, "document", ".txt,text/plain", False, False, False]


def signin(browser, origin, credentials):
    assert statuses(browser.navigate(origin + "/login")[0])[-1] == 200
    assert browser.script("document.forms[0].enctype") == "application/x-www-form-urlencoded"
    email, password = credentials
    hops, _ = browser.submit({"email": email, "password": password})
    assert statuses(hops) == [303, 200]
    assert native.header_value(hops[0][1], "Content-Type").startswith("application/x-www-form-urlencoded")
    assert browser.script("document.forms[0].enctype") == "application/x-www-form-urlencoded"


def submit(browser, expected, *, fields=None):
    hops, payload = browser.submit(fields)
    assert statuses(hops) == expected
    request, headers, _, _ = hops[0]
    assert request["method"] == "POST" and request["url"].endswith("/upload/create")
    assert native.header_value(headers, "Content-Type").startswith("multipart/form-data; boundary=")
    assert native.header_value(headers, "Origin") == request["url"].removesuffix("/upload/create")
    assert "candidate.txt" not in payload.decode() and b"actual file contents" not in payload
    if expected == [303, 200]:
        assert hops[1][0]["method"] == "GET" and hops[1][0]["url"].endswith("/account")


def main():
    baseline, setup, executable = [str(Path(arg).resolve()) for arg in sys.argv[1:4]]
    chrome = native.browser_binary(sys.argv[4])
    assert chrome, "The upload native gate requires Chrome or Chromium"
    env, alice, bob, identity = accounts(baseline, setup)
    with (storage_roots(env) as (private, limited),
          tempfile.TemporaryDirectory(prefix="fw-upload-media-", dir=os.environ["FRAMEWORK_TEST_TREE_ROOT"]) as media,
          server(executable, env) as (port, _),
          native.chrome(chrome) as browser):
        asserted = Path(media).resolve()
        permit = asserted / "candidate.txt"
        permit.write_bytes("actual file contents é\r\nnext line\n".encode())
        wrong_name = asserted / "candidate.bin"
        wrong_name.write_bytes(permit.read_bytes())
        malformed = asserted / "malformed.txt"
        malformed.write_bytes(b"invalid\x00file")
        oversized = asserted / "oversize.txt"
        oversized.write_bytes(b"a" * 8193)
        origin = f"http://127.0.0.1:{port}"
        signin(browser, origin, alice)
        load_upload(browser, origin)

        start = len(browser.events)
        assert browser.script("""(() => {
          const form = document.forms[0];
          form.requestSubmit();
          return form.querySelector('input[type=file]').validity.valueMissing;
        })()""")
        assert not browser.events_since(start, "Network.requestWillBeSent")
        assert not list(private.iterdir()) and not list(limited.iterdir())

        # Disable browser validity to exercise the server's empty-file decision.
        browser.script("document.forms[0].noValidate = true")
        submit(browser, [422])
        assert not list(private.iterdir()) and not list(limited.iterdir())

        for file, status, token in [(wrong_name, 422, None), (malformed, 422, None),
                                    (oversized, 413, None), (permit, 403, "A" * 43)]:
            load_upload(browser, origin)
            file_select(browser, file)
            submit(browser, [status], fields=None if token is None else {"_token": token})
            assert not list(private.iterdir()) and not list(limited.iterdir())

        load_upload(browser, origin)
        file_select(browser, permit)
        submit(browser, [303, 200])
        saved = private / ("account-" + identity[0])
        assert saved.read_bytes() == permit.read_bytes() and saved.stat().st_mode & 0o777 == 0o600
        load_upload(browser, origin)
        file_select(browser, permit)
        submit(browser, [409])
        assert list(private.iterdir()) == [saved] and saved.read_bytes() == permit.read_bytes()

        with native.chrome(chrome) as revoked:
            signin(revoked, origin, bob)
            load_upload(revoked, origin)
            file_select(revoked, permit)
            pair = {cookie["name"].removeprefix("fw-dev-"): cookie["value"] for cookie in revoked.cookies()}
            assert set(pair) == {"session", "csrf"}
            wire.pair_redirect(wire.request(port, "POST", "/logout", pair=pair,
                form={"_token": pair["csrf"]}), "/login", clear=True)
            submit(revoked, [403])
        assert list(private.iterdir()) == [saved] and not list(limited.iterdir())
    print("Owned Chrome submitted exact private file bytes with required selection, CSRF, and exclusive publication.")


if __name__ == "__main__":
    main()
