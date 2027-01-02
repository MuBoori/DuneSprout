"""Join the installed account page, workflow, transaction and worker in one disposable test."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import select
import shutil
import subprocess
import sys
import time
from unittest.mock import patch

import check_restore
import physical_backup
from check_restore import PAGE, enroll, signin
from test_native import HERE, ROOT, execute, repin
from account_commit_gate import owned_gate
from test_account_catalog import cli, psql, require_owned_environment
from test_authenticated import generate_auth
from test_generator import installed
import test_account_wire as wire


UPDATE = PAGE + "/update"
DRAFT = "Private first draft".ljust(160, "d")
EDITS = ["First private submission".ljust(160, "a"), "é" * 80]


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


def page(port, pair):
    return wire.clean(wire.request(port, "GET", PAGE, pair=pair), 200)


def private_to_owner(port, other):
    raw = page(port, other)
    assert all(value.encode() not in raw for value in
               (DRAFT, *EDITS, "Submission unavailable", "Receipt pending", "Receipt ready"))
    assert ("post", UPDATE) not in wire.Form(raw).forms


def on_listener(scenario):
    def run(app, first, second):
        with check_restore.server(app) as port:
            scenario(app, port, first, second)
    return run


@on_listener
def exercise(app, port, first, second):
    owner = signin(port, *first)
    other = signin(port, *second)

    def post(pair, path=UPDATE, **fields):
        form = {"_token": pair["csrf"], **fields}
        return wire.request(port, "POST", path, pair=pair, form=form)

    def isolated(revision):
        private_to_owner(port, other)
        wire.clean(post(other, id=target["id"], revision=revision, body="Wrong owner"), 403)

    assert all(len(value.encode()) == 160 for value in (DRAFT, *EDITS))
    wire.clean(post(owner, PAGE + "/create", body=DRAFT + " "), 422)
    wire.clean(post(owner, PAGE + "/create", body=DRAFT), 303, PAGE)
    draft = page(port, owner)
    parsed = wire.Form(draft)
    assert parsed.forms.count(("post", UPDATE)) == 1 and DRAFT.encode() in draft
    fields = dict(parsed.fields)
    target = {"id": fields["id"], "revision": fields["revision"]}
    assert target["revision"] == "1" and fields["_token"] == owner["csrf"]
    isolated("1")
    wire.clean(post(owner, **target, body=EDITS[1] + "x"), 422)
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
        raw = page(port, owner)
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
    print("Two accounts, one accepted edit, one recovered receipt and revoked session checks passed.")


def physical(app, first, second):
    exe = app / "_build/default/bootstrap/main.exe"
    psql("MIGRATION", "GRANT UPDATE(review_job_id) ON fw_owner_notes TO framework_owner_notes")
    with check_restore.server(app) as port:
        owner = signin(port, *first)
        wire.clean(wire.request(port, "POST", PAGE + "/create", pair=owner,
                                form={"_token": owner["csrf"], "body": DRAFT}), 303, PAGE)
        fields = dict(wire.Form(page(port, owner)).fields)
        edit = dict(id=fields["id"], revision="1", _token=owner["csrf"], body=EDITS[1])
    assert_rows(1, 0, 0, DRAFT)
    assert check_restore.session_counts() == "1|1|1"
    original = check_restore.snapshot(exe)
    backup = physical_backup.capture()

    with check_restore.server(app) as port:
        wire.clean(wire.request(port, "POST", UPDATE, pair=owner, form=edit), 303, PAGE)
        assert_rows(2, 1, 0, EDITS[1])
        assert "done" in check_restore.worker_once(app)
        assert page(port, owner).count(b"Receipt ready") == 1
        check_restore.logout(port, owner)
    assert_rows(2, 1, 1, EDITS[1])
    assert check_restore.session_counts() == "0|0|0"
    acknowledged = check_restore.snapshot(exe)
    assert acknowledged["manifest"] == original["manifest"]
    assert acknowledged["rows"]["fw_owner_notes"] != original["rows"]["fw_owner_notes"]
    backup.seal()

    # Even a valid base image can predate an acknowledged write and logout.
    with backup.restore(replay=False) as copy:
        assert_rows(1, 0, 0, DRAFT)
        assert check_restore.session_counts() == "1|1|1"
        assert check_restore.snapshot(exe) == original
        assert not copy.admit(exe, acknowledged)
        # Even matching durable rows cannot excuse a resurrected session.
        assert not copy.admit(exe, original)
        copy.require_closed()

    with backup.restore(replay=True) as copy:
        # Conversely an empty session table cannot excuse a missing write.
        assert check_restore.session_counts() == "0|0|0"
        assert not copy.admit(exe, original)
        assert copy.admit(exe, acknowledged)
        assert_rows(2, 1, 1, EDITS[1])
        assert "empty" in check_restore.worker_once(app)
        with check_restore.server(app) as port:
            wire.clean(wire.request(port, "GET", PAGE, pair=owner), 403)
            wire.clean(wire.request(port, "POST", UPDATE, pair=owner, form=edit), 403)
            fresh, other = signin(port, *first), signin(port, *second)
            raw = page(port, fresh)
            assert raw.count(b"Receipt ready") == 1 and EDITS[1].encode() in raw
            assert ("post", UPDATE) not in wire.Form(raw).forms
            private_to_owner(port, other)
            check_restore.logout(port, fresh)
            check_restore.logout(port, other)
        assert check_restore.session_counts() == "0|0|0"
        assert check_restore.snapshot(exe) == acknowledged
    print("Physical recovery rejected the stale backup and recovered one acknowledged edit, receipt and logout from WAL.")


def lose_confirmation(app, owner, fields):
    # Both roles must use the same private socket. Hold the sole note
    # until the producer reaches its UPDATE, past all session commits.
    lock = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1",
            os.environ["FRAMEWORK_TEST_MIGRATION_URI"]]
    with owned_gate(connections=2) as gate, check_restore.server(app, hold_submission=True) as held, \
            ThreadPoolExecutor(max_workers=1) as pool:
        with subprocess.Popen(lock, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as holder:
            try:
                holder.stdin.write("BEGIN; SELECT pg_backend_pid() FROM fw_owner_notes FOR UPDATE;\n")
                holder.stdin.flush()
                assert select.select([holder.stdout], [], [], 5)[0], "missing note lock"
                pid = int(holder.stdout.readline())
                request = pool.submit(wire.request, held, "POST", UPDATE, pair=owner, form=fields)
                deadline = time.monotonic() + 5
                while psql("ADMIN", f"""SELECT count(*) FROM pg_stat_activity
                        WHERE usename='framework_owner_notes' AND {pid}=ANY(pg_blocking_pids(pid))""") != "1":
                    assert not request.done() and time.monotonic() < deadline, "producer did not reach note lock"
                    time.sleep(0.025)
                gate.armed.set()
                holder.stdin.write("ROLLBACK;\n")
                holder.stdin.flush()
            finally:
                holder.stdin.close()
                assert holder.wait(timeout=5) == 0
        try:
            assert gate.confirmed.wait(timeout=5), "no confirmed submission commit"
            assert not request.done()
            assert_rows(2, 1, 0, EDITS[1])
        finally:
            gate.release.set()
        response = request.result(timeout=8)
    assert gate.selected == gate.commits_seen == 1 and not gate.errors, gate.errors
    return response


def interrupt_after_receipt(app):
    # A sequence records even a duplicate INSERT that later rolls back.
    psql("MIGRATION", """CREATE SEQUENCE effect_inserts;
        GRANT USAGE ON SEQUENCE effect_inserts TO framework_queue_worker;
        ALTER TABLE effects ADD COLUMN execution bigint NOT NULL DEFAULT nextval('public.effect_inserts')""")
    # Arm only after the worker reaches INSERT. Kill the worker before
    # releasing the confirmation, regardless of how many commits preceded it.
    with owned_gate() as gate:
        with check_restore.blocked_worker(app, ack=True) as (holder, child):
            gate.armed.set()
            holder.stdin.write("ROLLBACK;\n")
            holder.stdin.flush()
            assert gate.confirmed.wait(timeout=6), "no worker effect commit"
            assert child.poll() is None
            assert_rows(2, 1, 1, EDITS[1])
            assert psql("MIGRATION", "SELECT count(*) FROM fw_jobs WHERE active AND state=1 AND attempt=1") == "1"
    assert gate.selected == gate.commits_seen == 1 and not gate.errors, gate.errors


@on_listener
def reconcile(app, port, first, second):
    owner, other = signin(port, *first), signin(port, *second)

    def draft():
        raw = page(port, owner)
        form = wire.Form(raw)
        assert DRAFT.encode() in raw and b"Receipt" not in raw
        assert form.forms.count(("post", UPDATE)) == 1
        fields = dict(form.fields)
        assert fields["revision"] == "1" and fields["_token"] == owner["csrf"]
        return {key: fields[key] for key in ("id", "revision", "_token")}

    def unavailable(response):
        assert wire.clean(response, 503) == b"Service unavailable"
        assert not response[1].get_all("Retry-After")

    def submitted(label, receipts):
        raw = page(port, owner)
        assert raw.count(label) == 1 and EDITS[1].encode() in raw
        assert raw.count(b"Receipt pending") + raw.count(b"Receipt ready") == 1
        assert EDITS[0].encode() not in raw and ("post", UPDATE) not in wire.Form(raw).forms
        private_to_owner(port, other)
        assert_rows(2, 1, receipts, EDITS[1])

    wire.clean(wire.request(port, "POST", PAGE + "/create", pair=owner,
                            form={"_token": owner["csrf"], "body": DRAFT}), 303, PAGE)
    original = draft()
    private_to_owner(port, other)
    # A sequence increment survives rollback. Prove the request reached
    # the deferred constraint exactly once instead of failing earlier.
    psql("MIGRATION", """GRANT UPDATE(review_job_id) ON fw_owner_notes TO framework_owner_notes;
        CREATE SEQUENCE commit_checks;
        GRANT USAGE ON SEQUENCE commit_checks TO framework_owner_notes;
        CREATE FUNCTION reject_submission() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            PERFORM nextval('public.commit_checks');
            RAISE EXCEPTION 'fixture deferred rejection';
        END $$;
        CREATE CONSTRAINT TRIGGER reject_submission AFTER UPDATE ON fw_owner_notes
            DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION reject_submission()""")
    unavailable(wire.request(port, "POST", UPDATE, pair=owner, form=dict(original, body=EDITS[0])))
    assert psql("MIGRATION", "SELECT last_value,is_called FROM commit_checks") == "1|t"
    assert_rows(1, 0, 0, DRAFT)
    assert "empty" in check_restore.worker_once(app)
    private_to_owner(port, other)
    psql("MIGRATION", """DROP TRIGGER reject_submission ON fw_owner_notes;
        DROP FUNCTION reject_submission(); DROP SEQUENCE commit_checks""")

    # Re-read the draft before a distinct user action.
    fresh = draft()
    assert fresh["id"] == original["id"]
    unavailable(lose_confirmation(app, owner, dict(fresh, body=EDITS[1])))
    # Recover by reading persisted state on the original listener. No retry.
    submitted(b"Receipt pending", 0)
    interrupt_after_receipt(app)
    submitted(b"Receipt ready", 1)
    check_restore.recover_worker(app)
    assert "empty" in check_restore.worker_once(app)
    assert psql("MIGRATION", "SELECT count(*) FROM fw_jobs WHERE NOT active AND state=2 AND attempt=2") == "1"
    assert psql("MIGRATION", "SELECT last_value,is_called FROM effect_inserts") == "1|t"
    submitted(b"Receipt ready", 1)
    for pair in (owner, other):
        wire.pair_redirect(wire.request(port, "POST", "/logout", pair=pair,
                                        form={"_token": pair["csrf"]}), "/login", clear=True)
        wire.clean(wire.request(port, "GET", PAGE, pair=pair), 403)
    assert_rows(2, 1, 1, EDITS[1])
    assert psql("MIGRATION", "SELECT count(*) FROM fw_sessions") == "0"
    print("Private submission reconciled one deferred rejection and one lost acknowledgement "
          "with one job, effect and receipt.")
    print("Worker restart after receipt commit settled one job in two attempts with one effect insert.")


def maintenance(app, first, second):
    def create(port, contents):
        wire.clean(wire.request(port, "POST", PAGE + "/create", pair=owner,
                                form={"_token": owner["csrf"], "body": contents}), 303, PAGE)
        parsed = wire.Form(page(port, owner))
        assert parsed.forms.count(("post", UPDATE)) == 1
        fields = dict(parsed.fields)
        assert fields["revision"] == "1" and fields["_token"] == owner["csrf"]
        return {key: fields[key] for key in ("id", "revision", "_token")}

    def submit(listener, fields):
        return wire.request(listener, "POST", UPDATE, pair=owner, form=dict(fields, body=EDITS[1]))

    def withheld(listener, fields):
        raw = page(listener, owner)
        response = submit(listener, fields)
        assert response[0] == 403, ("unavailable submission returned", response[0])
        wire.clean(response, 403)
        assert ("post", UPDATE) not in wire.Form(raw).forms, "unavailable submission was offered"
        assert b"Submission unavailable" in raw and DRAFT.encode() in raw
        assert b"Receipt" not in raw
        private_to_owner(listener, other)
        assert "empty" in check_restore.worker_once(app)

    limit = 2**63 - 1
    with check_restore.server(app) as port:
        owner, other = signin(port, *first), signin(port, *second)
        psql("MIGRATION", "GRANT UPDATE(review_job_id) ON fw_owner_notes TO framework_owner_notes")
        last = create(port, DRAFT)
        psql("MIGRATION", f"UPDATE fw_owner_notes SET revision={limit}")
        withheld(port, dict(last, revision=str(limit)))
        assert_rows(limit, 0, 0, DRAFT)

        # Keep the original session, CSRF token and row across a writer restart.
        original = create(port, EDITS[0])

    # This cluster is exclusive to the drill. Require both application pools
    # to disconnect before the revised writer can accept the saved request.
    deadline = time.monotonic() + 3
    while psql("ADMIN", """SELECT count(*) FROM pg_stat_activity WHERE datname=current_database()
            AND usename IN ('framework_account','framework_owner_notes')""") != "0":
        assert time.monotonic() < deadline, "previous application still connected"
        time.sleep(0.05)
    with check_restore.server(edited_app(app)) as updated:
        withheld(updated, original)
        assert EDITS[0].encode() in page(updated, owner)
        assert psql("MIGRATION", """SELECT revision,body,review_job_id IS NULL FROM fw_owner_notes
            ORDER BY id""") == f"{limit}|{DRAFT}|t\n1|{EDITS[0]}|t"
        assert psql("MIGRATION", "SELECT count(*) FROM fw_jobs") == "0"

        # Positive control on the edited build, at the last safe increment.
        psql("MIGRATION", f"UPDATE fw_owner_notes SET revision={limit-1} WHERE revision=1")
        parsed = wire.Form(page(updated, owner))
        assert parsed.forms.count(("post", UPDATE)) == 1
        fields = dict(parsed.fields)
        current = dict(original, revision=str(limit-1))
        assert all(fields[k] == v for k, v in current.items())
        wire.clean(submit(updated, current), 303, PAGE)
        wire.clean(submit(updated, current), 403)
        assert "done" in check_restore.worker_once(app)
        assert "empty" in check_restore.worker_once(app)
        raw = page(updated, owner)
        assert ("post", UPDATE) not in wire.Form(raw).forms
        assert raw.count(b"Receipt ready") == raw.count(b"Submission unavailable") == 1
        assert DRAFT.encode() in raw and EDITS[1].encode() in raw
        private_to_owner(updated, other)
        assert psql("MIGRATION", """SELECT revision,body,review_job_id IS NULL FROM fw_owner_notes
            ORDER BY id""") == f"{limit}|{DRAFT}|t\n{limit}|{EDITS[1]}|f"
        assert psql("MIGRATION", """SELECT (SELECT count(*) FROM fw_jobs),
            (SELECT count(*) FROM fw_native_items), (SELECT count(*) FROM effects),
            (SELECT count(*) FROM fw_native_receipts)""") == "1|1|1|1"
    print("Workflow edit retired the previous writer, verified a withheld form, denied unchanged POST "
          "and one last safe revision with receipt.")


def drill(app, scenario):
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
    scenario(app, first, second)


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


def edited_app(app):
    return app.parent / "rule-edit" / app.name


def verify_app(app, profile):
    repin(app)
    execute(app, "dune", "build", "-j", "1", "--root", ".", "--profile", profile, "@verify")


def check(app, profile):
    verify_app(app, profile)
    edited = shutil.copytree(app, edited_app(app), ignore=shutil.ignore_patterns("_build"))
    replace_once(edited / "app/repositories/note_review.ml",
                 "when revision < Int64.max_int", "when revision > 1L && revision < Int64.max_int")
    verify_app(edited, profile)
    for scenario in ("exercise", "physical", "reconcile", "maintenance"):
        subprocess.run([sys.executable, "-B", ROOT / "test/with_postgres.py", "--fsync", "--owned-tree",
                        sys.executable, "-B", __file__, scenario, app], check=True, timeout=150)


def qualify(app, env, profile):
    # Share the installed compiler and generated application, never the data.
    # Restore uses two clusters. Each private submission scenario starts fresh.
    check_restore.qualify(app, env, profile)
    with patch.dict(os.environ, env, clear=True):
        migration(app)
        install_review(app)
        check(app, profile)


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("requires assertions")
    os.umask(0o077)
    scenarios = {"exercise": exercise, "physical": physical, "reconcile": reconcile, "maintenance": maintenance}
    if len(sys.argv) == 3 and sys.argv[1] in scenarios:
        drill(Path(sys.argv[2]), scenarios[sys.argv[1]])
    else:
        parser = argparse.ArgumentParser()
        parser.add_argument("--profile", required=True, choices=("dev", "release"))
        installed(parser.parse_args().profile, generate_project=generate_auth, qualify=qualify,
                  extra_packages=("framework-auth", "framework-crypto"), jobs=1)
