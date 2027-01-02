"""Two unrelated browser sessions exercise owner-private notes on owned PostgreSQL."""
from concurrent.futures import ThreadPoolExecutor
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import test_account_browser as native
import test_account_catalog as catalog
import test_account_wire as wire

generated = sys.argv[1] == "--generated"
if generated:
    executable, account_grants, grants, assets, chrome = sys.argv[2:7]
    profile = sys.argv[7]
    assert profile in ("frontend", "ordinary")
    frontend = profile == "frontend"
    assert len(sys.argv) == (8 if frontend else 9)
    executable = str(Path(executable).resolve())
    catalog.require_owned_environment()
    env = wire.environment("test", FRAMEWORK_ASSET_ROOT=str(Path(assets).resolve()),
                           FRAMEWORK_ACCOUNTS_DATABASE_URL=os.environ["FRAMEWORK_TEST_ACCOUNT_URI"])
    migrations = dict(env, FRAMEWORK_MIGRATION_DATABASE_URL=os.environ["FRAMEWORK_TEST_MIGRATION_URI"])
    from discovery_schema import DiscoverySchema

    embedded = json.loads(subprocess.check_output(
        [executable,"schema","migrate-output-v1","--json"], env=env, timeout=10))
    migration_schema = DiscoverySchema(embedded["data"]["document"])

    def migrate_command(*args):
        result = json.loads(subprocess.check_output([executable,*args,"--json"], env=migrations, timeout=25))
        assert migration_schema.accepts(result), result
        return result

    plan = migrate_command("migrate", "--pretend")
    assert [item["name"] for item in plan["data"]] == [
        "create_account_login","add_recipient_session_lock","create_owner_notes"]
    assert catalog.psql("MIGRATION", "SELECT to_regclass('fw_owner_notes') IS NULL") == "t"
    assert migrate_command("migrate")["ok"]
    assert all(row["state"] == "applied" for row in migrate_command("migrate:status")["data"])
    catalog.psql("MIGRATION", Path(account_grants).read_text())
    alice, alice_password = "first-owner@example.test", secrets.token_urlsafe(24)
    bob, bob_password = "second-owner@example.test", secrets.token_urlsafe(24)
    setup = dict(env, FRAMEWORK_ACCOUNT_SETUP_DATABASE_URL=os.environ["FRAMEWORK_TEST_SETUP_URI"])
    def provision(address, password, settings=setup):
        return subprocess.run([executable,"account:setup",address], env=settings,
                              input=password.encode(), capture_output=True, timeout=20)
    assert provision(alice,alice_password).returncode == 0
    assert provision(bob,bob_password).returncode == 0
    assert provision(alice,bob_password).returncode == 4
    assert provision("invalid","secret", dict(setup,FRAMEWORK_ENV="production")).returncode == 2
    assert provision("will-not-enroll@example.test",alice_password,
                     dict(setup,FRAMEWORK_ACCOUNT_SETUP_DATABASE_URL=os.environ["FRAMEWORK_TEST_ACCOUNT_URI"])).returncode == 5
else:
    baseline, setup, executable, grants, chrome = sys.argv[1:6]
    baseline, setup, executable = [str(Path(path).resolve()) for path in (baseline, setup, executable)]
    env, alice, alice_password = wire.owned_setup(baseline, setup, "first-owner@example.test")
    bob, bob_password = "second-owner@example.test", secrets.token_urlsafe(24)
    assert catalog.setup(bob, bob_password.encode())[0] == 0
    if grants != "baseline":
        migration_env = dict(os.environ, FRAMEWORK_ENV="test")
        subprocess.run([executable, "preview"], env=migration_env, check=True, capture_output=True, timeout=25)
        assert catalog.psql("MIGRATION", "SELECT to_regclass('fw_owner_notes') IS NULL") == "t"
        subprocess.run([executable, "migrate"], env=migration_env, check=True, capture_output=True, timeout=25)

chrome = native.browser_binary(chrome)
assert chrome, "the private notes browser gate requires Chrome"
if grants != "baseline":
    catalog.psql("ADMIN", "CREATE ROLE framework_owner_notes LOGIN; "
                 "GRANT CONNECT ON DATABASE framework_test TO framework_owner_notes")
    catalog.psql("MIGRATION", Path(grants).read_text())
    params = dict(host=os.environ["FRAMEWORK_TEST_SOCKET"], dbname="framework_test", user="framework_owner_notes")
    # The account binding omits the port. libpq receives 5432 for both bindings.
    uri = "postgresql:///?" + urlencode(dict(params, port="5432"))
    setting = "FRAMEWORK_OWNER_NOTES_DATABASE_URL" if generated else "FRAMEWORK_TEST_OWNER_NOTES_URI"
    env[setting] = uri
    os.environ["FRAMEWORK_TEST_OWNER_NOTES_URI"] = uri
    for denied in ("SELECT verifier FROM fw_accounts",
                   "UPDATE fw_accounts SET active=false",
                   "DELETE FROM fw_sessions",
                   "UPDATE fw_owner_notes SET owner_id=1"):
        catalog.psql("OWNER_NOTES", denied, error="42501")
    catalog.psql("ACCOUNT", "SELECT id FROM fw_owner_notes", error="42501")
    if generated:
        for unsafe in ("postgresql://framework_owner_notes@127.0.0.1/framework_test",
                       os.environ["FRAMEWORK_TEST_ACCOUNT_URI"],
                       "postgresql:///?" + urlencode(dict(host="/tmp",dbname="framework_test",user="framework_owner_notes"))):
            wire.refused(["--port","0"], dict(env, FRAMEWORK_OWNER_NOTES_DATABASE_URL=unsafe), 2,
                         "Invalid configuration setting FRAMEWORK_OWNER_NOTES_DATABASE_URL.", exe=executable)
        other_db = "generated_notes_empty"
        catalog.psql("ADMIN", f"CREATE DATABASE {other_db} OWNER framework_migrator")
        other = "postgresql:///?" + urlencode(dict(
            host=os.environ["FRAMEWORK_TEST_SOCKET"], dbname=other_db, user="framework_owner_notes"))
        wire.refused(["--port","0"], dict(env, FRAMEWORK_OWNER_NOTES_DATABASE_URL=other), 2,
                     "Account and notes settings require the same database target.", exe=executable)
        assert catalog.psql("ADMIN", f"SELECT sessions FROM pg_stat_database WHERE datname='{other_db}'") == "0"
        other_port = "postgresql:///?" + urlencode(dict(params, port="5433"))
        wire.refused(["--port","0"], dict(env, FRAMEWORK_OWNER_NOTES_DATABASE_URL=other_port), 2,
                     "Account and notes settings require the same database target.", exe=executable)
        offline = dict(env, FRAMEWORK_ACCOUNTS_DATABASE_URL="unusable", FRAMEWORK_OWNER_NOTES_DATABASE_URL="unusable")
        declarations = json.loads(subprocess.check_output([executable,"inspect","--json"], env=offline, timeout=10))
        commands = {item["name"]:item for item in declarations["data"]["commands"]}
        assert commands["account:setup"]["effect"] == "database_write"
        assert all(not command.startswith("notes:") for command in commands)
    else:
        catalog.psql("OWNER_NOTES", "SELECT id FROM notes", error="42501")
        declarations = json.loads(subprocess.check_output([executable, "routes"], env=env, timeout=10))
    routes = [r for r in declarations["data"]["routes"] if r["name"].startswith("accounts.notes.")
              and r["path"] != "/account/notes/data"]
    assert sorted((r["method"],r["path"],r["csrf"]) for r in routes) == sorted([
        ("GET","/account/notes","safe_method"), ("POST","/account/notes/create","required"),
        ("POST","/account/notes/update","required"), ("POST","/account/notes/delete","required")])
    assert all(r["access"] == {"kind":"protected","policy":"accounts.authenticated"} for r in routes)

page = "/account/notes"

def statuses(hops):
    return [hop[2]["status"] for hop in hops]

def pair(browser):
    return {cookie["name"].removeprefix("fw-dev-"):cookie["value"] for cookie in browser.cookies()}

def forms(browser, path):
    return browser.script("""Array.from(document.forms).filter(f => new URL(f.action).pathname === %s)
      .map(f => Object.fromEntries(new FormData(f).entries()))""" % json.dumps(path))

def submit(browser, path, *, body=None):
    return browser.document(lambda: browser.script("""(() => {
      const f = Array.from(document.forms).find(f => new URL(f.action).pathname === %s);
      if (!f) throw Error('missing approved form');
      const value = %s;
      if (value !== null) f.elements.namedItem('body').value = value;
      setTimeout(() => f.requestSubmit(), 0);
    })()""" % (json.dumps(path), json.dumps(body))))

def signin(browser, origin, email, password):
    browser.navigate(origin+"/login")
    assert statuses(browser.submit({"email":email,"password":password})[0]) == [303,200]
    hops, body = browser.navigate(origin+page)
    assert statuses(hops) == [200], "signed-in owner has no usable notes route"
    assert b"Your private notes" in body

listener_args = ["--port=0"] if generated else ["--accounts","--port=0"]
if generated:
    for count in (1, 2, 3, 4):
        with wire.server(*listener_args, f"--http-domains={count}", env=env, exe=executable) as port:
            assert wire.request(port, "GET", "/")[0] == 200
            assert wire.request(port, "GET", "/account/notes")[0] == 403
            for role in ("framework_account", "framework_owner_notes"):
                assert catalog.psql("ADMIN", f"SELECT count(*) FROM pg_stat_activity WHERE usename='{role}'") == str(count)
    if not frontend:
        sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "application_skeleton"))
        from worker_crossover import exercise
        exercise(sys.argv[8], env, (alice, alice_password), (bob, bob_password), wire, catalog)
    print("Installed account and notes bindings each opened one initial connection per worker at counts 1 through 4.")
    listener_args.append("--http-domains=3")
    if frontend:
        sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "application_skeleton"))
        from notes_frontend_browser import qualify_frontend
        with wire.server(*listener_args, env=env, exe=executable) as port:
            origin = f"http://127.0.0.1:{port}"
            with native.chrome(chrome) as first, native.chrome(chrome) as second:
                for browser, email, password, marker in ((first, alice, alice_password, "first opaque note"),
                                                        (second, bob, bob_password, "second opaque note")):
                    signin(browser, origin, email, password)
                    assert statuses(submit(browser, page+"/create", body=marker)[0]) == [303, 200]
                qualify_frontend(first, second, origin, port, wire, pair, catalog,
                                 {"email": bob, "password": bob_password})
        print("Installed preprovisioned frontend passed native browser traffic with three HTTP domains.")
        sys.exit(0)

with wire.server(*listener_args, env=env, exe=executable) as port:
    origin = f"http://127.0.0.1:{port}"
    if generated:
        status, get_headers, stylesheet = wire.request(port,"GET","/build/static/app.css")
        connection = HTTPConnection("127.0.0.1", port, timeout=8)
        try:
            connection.request("HEAD", "/build/static/app.css", headers={"Connection":"close"})
            head = connection.getresponse()
            assert status == head.status == 200 and stylesheet and not head.read()
            assert get_headers.get("Content-Length") == head.getheader("Content-Length") == str(len(stylesheet))
        finally:
            connection.close()
    with native.chrome(chrome) as first, native.chrome(chrome) as second:
        signin(first, origin, alice, alice_password)
        signin(second, origin, bob, bob_password)
        assert wire.request(port, "GET", page)[0] == 403
        first_note = "<b>first private note</b>".ljust(160, "&")
        replacement = "é" * 80
        assert len(first_note.encode()) == len(replacement.encode()) == 160
        with ThreadPoolExecutor(max_workers=2) as workers:
            a = workers.submit(submit, first, page+"/create", body=first_note)
            b = workers.submit(submit, second, page+"/create", body="second private note")
            ra, rb = a.result(), b.result()
        assert statuses(ra[0]) == statuses(rb[0]) == [303,200], (statuses(ra[0]), statuses(rb[0]))
        assert b"&lt;b&gt;first private note&lt;/b&gt;" in ra[1] and b"<b>first private note</b>" not in ra[1]
        assert b"second private note" not in ra[1] and b"first private note" not in rb[1]
        first_form, = forms(first, page+"/update")
        second_form, = forms(second, page+"/update")
        assert first_form["body"] == first_note
        assert first_form["id"] != second_form["id"]
        first_pair, second_pair = pair(first), pair(second)
        status, headers, readback = wire.request(port, "GET", page, pair=first_pair)
        assert status == 200 and headers.get("Cache-Control") == "no-store"
        assert "default-src" in headers.get("Content-Security-Policy", "") and b"second private note" not in readback
        first_id, second_id = first_form["id"], second_form["id"]
        def post(path, who, **fields):
            return wire.request(port, "POST", page+"/"+path, pair=who, form=dict(fields,_token=who["csrf"]))
        for operation, values in [("update", {"body":"other owner overwrite"}), ("delete", {})]:
            denied = post(operation, first_pair, id=second_id, revision=second_form["revision"], **values)
            absent = post(operation, first_pair, id="9223372036854775807", revision=second_form["revision"], **values)
            assert denied[0] == absent[0] == 403 and denied[2] == absent[2]
        denied = wire.request(port, "POST", page+"/update", pair=second_pair,
                              form=dict(second_form, _token=first_pair["csrf"], body="wrong CSRF"))
        assert denied[0] == 403
        denied = wire.request(port, "POST", page+"/delete", pair=second_pair, origin=False,
                              form={"id":second_id,"revision":second_form["revision"],"_token":second_pair["csrf"]})
        assert denied[0] == 403
        assert post("create", first_pair, owner=second_id, body="forged owner")[0] == 422
        assert post("update", first_pair, id=first_id, revision=first_form["revision"], body="")[0] == 422
        for invalid in (first_note + "x", replacement + " ", "a\nb", "   "):
            assert post("create", first_pair, body=invalid)[0] == 422
            assert post("update", first_pair, id=first_id, revision=first_form["revision"], body=invalid)[0] == 422
        assert catalog.psql("MIGRATION", "SELECT count(*) FROM fw_owner_notes WHERE revision=1") == "2"
        hops, body = submit(first, page+"/update", body=replacement)
        assert statuses(hops) == [303,200] and replacement.encode() in body
        assert post("update", first_pair, id=first_id, revision=first_form["revision"], body="stale edit")[0] == 403
        assert post("delete", first_pair, id=first_id, revision=first_form["revision"])[0] == 403
        # Two tabs can both hold the same current form. Exactly one edit may commit.
        current_form, = forms(first, page+"/update")
        expected_revision = current_form["revision"]
        assert int(expected_revision) == int(first_form["revision"]) + 1
        assert current_form["body"] == replacement
        assert catalog.psql("MIGRATION", "SELECT body FROM fw_owner_notes WHERE revision=2") == replacement
        edits = ["first concurrent edit", "second concurrent edit"]
        with ThreadPoolExecutor(max_workers=2) as workers:
            outcomes = list(workers.map(lambda value: post("update", first_pair,
                id=first_id, revision=expected_revision, body=value)[0], edits))
        assert sorted(outcomes) == [303,403]
        winner = edits[outcomes.index(303)]
        hops, refreshed = first.navigate(origin+page)
        assert statuses(hops) == [200] and winner.encode() in refreshed
        latest, = forms(first, page+"/update")
        assert latest["id"] == first_id and latest["body"] == winner
        assert int(latest["revision"]) == int(expected_revision) + 1
        hops, body = second.navigate(origin+page)
        assert statuses(hops) == [200] and b"second private note" in body and winner.encode() not in body
        # Move only the winner to its last editable revision in this owned cluster.
        catalog.psql("MIGRATION", "UPDATE fw_owner_notes SET revision=9223372036854775806 WHERE revision=3")
        hops, _ = first.navigate(origin+page)
        assert statuses(hops) == [200]
        penultimate, = forms(first, page+"/update")
        assert penultimate["revision"] == "9223372036854775806"
        hops, body = submit(first, page+"/update", body=first_note)
        assert statuses(hops) == [303,200] and b"&lt;b&gt;first private note&lt;/b&gt;" in body
        assert b"<b>first private note</b>" not in body
        assert not forms(first, page+"/update"), "exhausted revision still offers Save"
        last = "9223372036854775807"
        delete, = forms(first, page+"/delete")
        assert (delete["id"], delete["revision"]) == (first_id, last)
        assert post("update", first_pair, id=first_id, revision=last, body="overflow")[0] == 403
        assert post("delete", second_pair, id=first_id, revision=last)[0] == 403
        assert catalog.psql("MIGRATION", "SELECT body FROM fw_owner_notes WHERE revision=9223372036854775807") == first_note
        hops, body = second.navigate(origin+page)
        assert statuses(hops) == [200] and b"first private note" not in body
        assert statuses(submit(first, page+"/delete")[0]) == [303,200]
        output = catalog.psql("MIGRATION", "SELECT body FROM fw_owner_notes ORDER BY id")
        assert output == "second private note"
        assert statuses(submit(second, page+"/delete")[0]) == [303,200]
        assert catalog.psql("MIGRATION", "SELECT count(*) FROM fw_owner_notes") == "0"
        for index in range(9):
            assert post("create", first_pair, body=f"bounded note {index}")[0] == 303
        with ThreadPoolExecutor(max_workers=2) as workers:
            outcomes = list(workers.map(lambda value: post("create", first_pair, body=value)[0],
                                        ["last slot A", "last slot B"]))
        assert sorted(outcomes) == [303,409]
        assert post("create", second_pair, body="separate quota")[0] == 303
        assert catalog.psql("MIGRATION", "SELECT count(*) FROM fw_owner_notes GROUP BY owner_id ORDER BY count(*)") == "1\n10"
        # At capacity, a mix of read-only and editable notes keeps each delete
        # button bound to its own row. The other account stays editable.
        catalog.psql("MIGRATION", "UPDATE fw_owner_notes SET revision=9223372036854775807 "
                     "WHERE body IN ('bounded note 0','bounded note 2')")
        hops, body = first.navigate(origin+page)
        assert statuses(hops) == [200]
        assert body.index(b"bounded note 0") < body.index(b"bounded note 2")
        assert len(forms(first, page+"/update")) == 8
        deletes = forms(first, page+"/delete")
        assert len(deletes) == 10
        assert [i for i, f in enumerate(deletes) if f["revision"] == last] == [0, 2]
        assert b"Delete read-only note 1" in body and b"Delete read-only note 2" in body
        assert statuses(submit(first, page+"/delete")[0]) == [303,200]
        assert catalog.psql("MIGRATION", "SELECT body FROM fw_owner_notes WHERE revision=9223372036854775807") == "bounded note 2"
        second.navigate(origin+page)
        other, = forms(second, page+"/update")
        assert other["body"] == "separate quota"
        first.navigate(origin+"/account")
        assert statuses(first.submit()[0]) == [303,303,200]
        assert wire.request(port, "GET", page, pair=first_pair)[0] == 403
        assert post("create", first_pair, body="revoked writer")[0] == 403
        assert wire.request(port, "GET", page, pair=second_pair)[0] == 200
print("Native owner-private notes passed concurrent CRUD, cross-owner denial and CSRF checks.")
if generated:
    from generated_account_rehash import check_generated_rehash
    check_generated_rehash(executable, env, Path(account_grants).parent, domains=2)
