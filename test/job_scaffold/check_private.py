"""Join the installed account page, workflow, transaction and worker in one disposable test."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import secrets
import subprocess
import sys
from unittest.mock import patch

import check_restore
from test_native import HERE, ROOT, execute, repin
from test_account_catalog import cli, psql, require_owned_environment
from test_authenticated import generate_auth
from test_generator import installed
import test_account_wire as wire


PAGE = "/account/notes"
UPDATE = PAGE + "/update"
DRAFT = "Private first draft"
EDITS = ["First private submission", "Second private submission"]


def enroll(exe, email):
    password = secrets.token_urlsafe(24)
    settings = wire.environment("test", FRAMEWORK_ACCOUNT_SETUP_DATABASE_URL=os.environ["FRAMEWORK_TEST_SETUP_URI"])
    subprocess.run([exe, "account:setup", email], input=password.encode(), env=settings,
                   capture_output=True, timeout=20, check=True)
    return email, password


def signin(port, email, password):
    pair = wire.pair_redirect(wire.request(port, "GET", "/login"), "/login")
    credentials = {"email": email, "password": password, "_token": pair["csrf"]}
    active = wire.pair_redirect(wire.request(port, "POST", "/login", form=credentials, pair=pair), "/account")
    assert all(pair[key] != active[key] for key in pair)
    wire.clean(wire.request(port, "GET", PAGE, pair=pair), 403)
    return active


def assert_rows(revision, jobs, receipts, body):
    values = psql("MIGRATION", """SELECT revision, body,
        (SELECT count(*) FROM fw_jobs), (SELECT count(*) FROM fw_native_items),
        (SELECT count(*) FROM fw_native_receipts), (SELECT count(*) FROM effects),
        (SELECT count(*) FROM fw_native_items i JOIN fw_jobs j ON j.id=i.original_job_id
         WHERE j.id=n.review_job_id),
        (SELECT count(*) FROM fw_native_items i JOIN fw_native_receipts r ON r.work_item_id=i.id
         JOIN effects e ON e.id=i.original_job_id WHERE e.id=n.review_job_id)
        FROM fw_owner_notes n""")
    expected = (revision, body, jobs, jobs, receipts, receipts, jobs, receipts)
    assert values == "|".join(map(str, expected)), "unexpected note, dispatch, effect or receipt"


def exercise(app, port, first, second):
    owner = signin(port, *first)
    other = signin(port, *second)

    def page(pair):
        return wire.clean(wire.request(port, "GET", PAGE, pair=pair), 200)

    def post(pair, path=UPDATE, **fields):
        form = {"_token": pair["csrf"], **fields}
        return wire.request(port, "POST", path, pair=pair, form=form)

    def isolated(revision):
        raw = page(other)
        assert all(value.encode() not in raw for value in (DRAFT, *EDITS, "Receipt pending", "Receipt ready"))
        assert ("post", UPDATE) not in wire.Form(raw).forms
        wire.clean(post(other, id=target["id"], revision=revision, body="Wrong owner"), 403)

    wire.clean(post(owner, PAGE + "/create", body=DRAFT), 303, PAGE)
    draft = page(owner)
    parsed = wire.Form(draft)
    assert parsed.forms.count(("post", UPDATE)) == 1 and DRAFT.encode() in draft
    fields = dict(parsed.fields)
    target = {"id": fields["id"], "revision": fields["revision"]}
    assert target["revision"] == "1" and fields["_token"] == owner["csrf"]
    isolated("1")
    wire.clean(post(owner, **target, body="Rejected", _token=other["csrf"]), 403)
    wire.clean(post(owner, **target, body="Rejected", owner_id="1"), 422)
    assert_rows(1, 0, 0, DRAFT)

    # The producer may enqueue but cannot yet attach a job to the note.
    # The failed conditional update must also undo the dispatch.
    wire.clean(post(owner, **target, body="Rollback"), 503)
    assert_rows(1, 0, 0, DRAFT)
    psql("MIGRATION", "GRANT UPDATE(review_job_id) ON fw_owner_notes TO framework_owner_notes")
    with ThreadPoolExecutor(max_workers=2) as tabs:
        replies = list(tabs.map(lambda value: post(owner, **target, body=value), EDITS))
    statuses = [reply[0] for reply in replies]
    assert sorted(statuses) == [303, 403], statuses
    wire.clean(replies[statuses.index(303)], 303, PAGE)
    winner = EDITS[statuses.index(303)]
    assert_rows(2, 1, 0, winner)

    def closed(status, receipts):
        raw = page(owner)
        assert raw.count(status) == 1 and winner.encode() in raw
        assert ("post", UPDATE) not in wire.Form(raw).forms
        # The old tab is stale. Even the current revision cannot repeat the transition.
        wire.clean(post(owner, **target, body="Stale"), 403)
        wire.clean(post(owner, id=target["id"], revision="2", body="Repeat"), 403)
        isolated("2")
        assert_rows(2, 1, receipts, winner)

    closed(b"Receipt pending", 0)
    check_restore.crash_before_commit(app)
    assert psql("MIGRATION", "SELECT count(*) FROM fw_jobs WHERE active AND state=1 AND attempt=1") == "1"
    closed(b"Receipt pending", 0)
    check_restore.recover_worker(app)
    assert "empty" in check_restore.worker_once(app)
    assert psql("MIGRATION", "SELECT count(*) FROM fw_jobs WHERE active") == "0"
    closed(b"Receipt ready", 1)
    wire.pair_redirect(post(owner, "/logout"), "/login", clear=True)
    wire.clean(wire.request(port, "GET", PAGE, pair=owner), 403)
    wire.clean(post(owner, PAGE + "/create", body="After logout"), 403)
    isolated("2")
    wire.pair_redirect(post(other, "/logout"), "/login", clear=True)
    assert psql("MIGRATION", "SELECT count(*) FROM fw_sessions") == "0"
    assert_rows(2, 1, 1, winner)


def drill(app):
    require_owned_environment()
    if Path(os.environ["FRAMEWORK_TEST_TREE_ROOT"]) != Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent:
        raise RuntimeError("requires an isolated PostgreSQL process tree")
    exe = app / "_build/default/bootstrap/main.exe"
    assert psql("ADMIN", "SELECT count(*) FROM pg_tables WHERE schemaname='public'") == "0"
    plan = cli("migrate", "--pretend", executable=exe)
    assert plan[-1]["name"] == "add_note_review"
    cli("migrate", executable=exe)
    psql("ADMIN", """CREATE ROLE framework_owner_notes LOGIN; CREATE ROLE framework_queue_worker LOGIN;
        GRANT CONNECT ON DATABASE framework_test TO framework_owner_notes, framework_queue_worker""")
    for grants in ("account-grants.sql", "owner-notes-grants.sql", "native-job-grants.sql"):
        psql("MIGRATION", (app / "config" / grants).read_text())
    psql("MIGRATION", """CREATE TABLE effects(id bigint PRIMARY KEY);
        GRANT INSERT,SELECT ON effects TO framework_queue_worker;
        GRANT SELECT (review_job_id) ON fw_owner_notes TO framework_owner_notes""")
    assert psql("ADMIN", """SELECT NOT has_column_privilege('framework_queue_worker','fw_owner_notes','body','SELECT')
        AND NOT has_column_privilege('framework_owner_notes','fw_native_receipts','work_item_id','INSERT')""") == "t"
    first = enroll(exe, "first@example.test")
    second = enroll(exe, "second@example.test")
    env = wire.environment("test", FRAMEWORK_ASSET_ROOT=str(app / "public"),
                           FRAMEWORK_ACCOUNTS_DATABASE_URL=os.environ["FRAMEWORK_TEST_ACCOUNT_URI"],
                           FRAMEWORK_OWNER_NOTES_DATABASE_URL=check_restore.login("framework_owner_notes"))
    with wire.server("--port=0", env=env, exe=exe, cwd=app) as port:
        exercise(app, port, first, second)
    print("Two accounts, one accepted edit, one recovered receipt and revoked session checks passed.")


def replace_once(path, key, replacement):
    source = path.read_text()
    assert source.count(key) == 1, path.name
    path.write_text(source.replace(key, replacement))


def migration(app):
    migrations = app / "database/migrations"
    name = "m20261231020000_add_note_review"
    file = name + ".ml"
    (migrations / file).write_bytes((HERE / "private" / file).read_bytes())
    replace_once(migrations / "dune", "(modules app_migrations ", f"(modules app_migrations {name} ")
    last = "  M20261205020000_create_owner_notes.migration;"
    replace_once(migrations / "app_migrations.ml", last, last + f"\n  {name.capitalize()}.migration;")


def install_review(app):
    repositories = app / "app/repositories"
    replace_once(repositories / "dune", "(modules owner_notes)", "(modules owner_notes note_review)")
    for file in ("note_review.ml", "note_review.mli"):
        (repositories / file).write_bytes((HERE / "private" / file).read_bytes())
    page = "owner_notes_browser.ml"
    (app / "bootstrap" / page).write_bytes((HERE / "private" / page).read_bytes())


def check(app, profile):
    repin(app)
    execute(app, "dune", "build", "-j", "1", "--root", ".", "--profile", profile, "@verify")
    subprocess.run([sys.executable, "-B", ROOT / "test/with_postgres.py", "--fsync", "--owned-tree",
                    sys.executable, "-B", __file__, "exercise", app], check=True, timeout=150)


def qualify(app, env, profile):
    # Share the installed compiler and generated application, never the data.
    # Restore uses two isolated clusters. Start the private workflow on a third.
    check_restore.qualify(app, env, profile)
    with patch.dict(os.environ, env, clear=True):
        migration(app)
        install_review(app)
        check(app, profile)


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("requires assertions")
    os.umask(0o077)
    if sys.argv[1:2] == ["exercise"]:
        drill(Path(sys.argv[2]))
    else:
        parser = argparse.ArgumentParser()
        parser.add_argument("--profile", required=True, choices=("dev", "release"))
        installed(parser.parse_args().profile, generate_project=generate_auth, qualify=qualify,
                  extra_packages=("framework-auth", "framework-crypto"), jobs=1)
