"""Independent listeners and PostgreSQL for opt-in recent password confirmation."""
import json
import os
from pathlib import Path
import secrets
import re
import subprocess
import sys
from urllib.parse import urlencode
from concurrent.futures import ThreadPoolExecutor
import time

from account_commit_gate import owned_gate
import test_storage_processes as storage

import test_account_catalog as catalog
import test_account_wire as wire

EMAIL_FORM = "/account/confirm-password"
EMAIL_VIEW = "/account/sign-in-email"
EXPIRY_FORM = "/account/confirm-session"
EXPIRY_VIEW = "/account/session-expiry"
ENABLE = ("--accounts", "--recent-password", "--port=0")
V2 = "fw-argon2id-v2$AgICAgICAgICAgICAgICAg$rDsNZfCMFOteS71I6o32FThEPvLTausjGWpoUmaBF5c"


def uri(user, database="framework_test", socket=None):
    return "postgresql:///?" + urlencode({
        "host": socket or os.environ["FRAMEWORK_TEST_SOCKET"], "user": user, "dbname": database})


def query(statement):
    return catalog.psql("MIGRATION", statement)


def login(port, email, password):
    pair = wire.pair_redirect(wire.request(port, "GET", "/login"), "/login")
    return wire.pair_redirect(wire.request(port, "POST", "/login", pair=pair,
        form={"_token": pair["csrf"], "email": email, "password": password}), "/account")


def confirm(port, pair, password, form_path=EMAIL_FORM, **options):
    return wire.request(port, "POST", form_path, pair=pair,
                        form={"_token": pair["csrf"], "password": password}, **options)


def sensitive_read(port, path, pair):
    status, headers, body = wire.request(port, "GET", path, pair=pair)
    assert status == 200 and not headers.get_all("Set-Cookie") and not headers.get_all("Location")
    assert headers.get_all("Referrer-Policy") == ["no-referrer"]
    assert headers.get_all("Cache-Control") == ["no-store"]
    assert "default-src 'none'" in headers["Content-Security-Policy"]
    return body


def session_state(pair):
    digest, _ = wire.digests(pair)
    return query(f"""SELECT id,revision,idle_end_ms FROM fw_sessions
        WHERE session_digest='{digest}'""")


def receipt(pair):
    digest, _ = wire.digests(pair)
    return query(f"""SELECT r.purpose,r.generation,r.credential_revision,r.expires_ms-r.confirmed_ms
        FROM public.fw_recent_password r JOIN public.fw_sessions s ON s.id=r.session_id
        WHERE s.session_digest='{digest}'""")


def reset_admission():
    query("TRUNCATE fw_login_buckets; UPDATE fw_login_gate SET physical=0, floor_ms=0")


def install(exe, sql_file, env):
    assert query("SELECT to_regclass('public.fw_recent_password') IS NULL") == "t"
    wire.refused(ENABLE, env, 2, "Invalid account configuration", exe=exe)
    wire.refused(("--recent-password", "--port=0"), env, 2, "Invalid account configuration", exe=exe)
    setting = "FRAMEWORK_ACCOUNTS_RECENT_DATABASE_URL"
    for value in (uri("framework_account"), uri("framework_account_recent", "different")):
        wire.refused(ENABLE, dict(env, **{setting: value}), 2, "Invalid account configuration", exe=exe)
    catalog.psql("ADMIN", """CREATE ROLE framework_account_recent LOGIN;
        GRANT CONNECT ON DATABASE framework_test TO framework_account_recent""")
    promote = dict(env, **{setting: uri("framework_account_recent")})
    wire.refused(ENABLE, promote, 5, "Account services unavailable", exe=exe)
    query(Path(sql_file).read_text())
    query("REVOKE INSERT ON public.fw_recent_password FROM framework_account_recent")
    wire.refused(ENABLE, promote, 5, "Account services unavailable", exe=exe)
    query("""GRANT INSERT ON public.fw_recent_password TO framework_account_recent;
        REVOKE UPDATE (expires_ms) ON public.fw_recent_password FROM framework_account_recent""")
    wire.refused(ENABLE, promote, 5, "Account services unavailable", exe=exe)
    query("GRANT UPDATE (expires_ms) ON public.fw_recent_password TO framework_account_recent")
    assert query("SELECT count(*) FROM public.fw_recent_password") == "0"
    wire.refused((*ENABLE, "--account-passwords=promote"), promote, 2, "Invalid account configuration", exe=exe)
    wire.refused(("--accounts", "--port=0"), dict(promote, FRAMEWORK_ACCOUNTS_DATABASE_URL=uri("framework_account_recent")),
                 2, "Invalid account configuration", exe=exe)
    os.environ["FRAMEWORK_TEST_RECENT_URI"] = uri("framework_account_recent")
    catalog.psql("ACCOUNT", "SELECT purpose FROM public.fw_recent_password", error="42501")
    catalog.psql("RECENT", "UPDATE public.fw_accounts SET credential_revision=2", error="42501")
    catalog.psql("RECENT", "UPDATE public.fw_sessions SET account_id=1", error="42501")
    catalog.psql("RECENT", "DELETE FROM public.fw_recent_password", error="42501")
    return promote


def apply_recovery_credential(email):
    catalog.psql("ADMIN", """CREATE ROLE framework_account_recovery LOGIN;
        GRANT CONNECT ON DATABASE framework_test TO framework_account_recovery""")
    os.environ["FRAMEWORK_TEST_RECOVERY_URI"] = uri("framework_account_recovery")
    query("""GRANT USAGE ON SCHEMA public TO framework_account_recovery;
        GRANT SELECT (id,email_key,active,generation,credential_revision),
          UPDATE (lock_slot,verifier,generation,credential_revision)
        ON public.fw_accounts TO framework_account_recovery""")
    replacement = query("SELECT verifier FROM fw_accounts WHERE email_key='other@example.test'")
    assert re.fullmatch(r"fw-argon2id-v1[$][A-Za-z0-9_-]{22}[$][A-Za-z0-9_-]{43}", replacement)
    catalog.psql("RECOVERY", f"""UPDATE public.fw_accounts SET generation=generation+1,
        credential_revision=credential_revision+1,verifier='{replacement}'
        WHERE email_key='{email}' AND active AND generation=1 AND credential_revision=2""")
    catalog.psql("RECOVERY", "SELECT purpose FROM public.fw_recent_password", error="42501")


def lifecycle(first, second, email, password, other_password):
    pair = login(first, email, password)
    sibling = login(second, email, password)
    reset_admission()
    wire.clean(wire.request(first, "GET", EMAIL_FORM), 403)
    wire.clean(wire.request(first, "GET", EMAIL_VIEW, pair=pair), 403)
    form = wire.clean(wire.request(first, "GET", EMAIL_FORM, pair=pair), 200)
    assert b'autocomplete="current-password"' in form and b'name="email"' not in form
    assert dict(wire.Form(form).fields)["_token"] == pair["csrf"]
    before = session_state(pair)
    assert before
    wire.clean(confirm(first, pair, password, origin=False), 403)
    forged = wire.request(first, "POST", EMAIL_FORM, pair=pair,
                          form={"_token": sibling["csrf"], "password": password})
    wire.clean(forged, 403)
    assert query("SELECT count(*) FROM fw_login_buckets") == "0" and not receipt(pair)
    wire.clean(confirm(first, pair, other_password), 403)
    assert not receipt(pair)
    assert query("SELECT coalesce(sum(attempts),0) FROM fw_login_buckets") == "3"

    query("REVOKE INSERT ON public.fw_recent_password FROM framework_account_recent")
    try:
        wire.clean(confirm(first, pair, password), 503)
        assert session_state(pair) == before and not receipt(pair)
    finally:
        query("GRANT INSERT ON public.fw_recent_password TO framework_account_recent")
    assert wire.clean(confirm(first, pair, password), 303, EMAIL_VIEW) == b""
    assert session_state(pair) == before and receipt(pair) == "sign_in_email|1|1|300000"
    assert email.encode() in sensitive_read(second, EMAIL_VIEW, pair)
    wire.clean(wire.request(second, "GET", EMAIL_VIEW, pair=sibling), 403)
    wire.clean(wire.request(second, "GET", EXPIRY_VIEW, pair=pair), 403)

    assert wire.clean(confirm(second, pair, password, EXPIRY_FORM), 303, EXPIRY_VIEW) == b""
    assert receipt(pair) == "current_session_expiry|1|1|300000" and session_state(pair) == before
    assert b"Current idle deadline" in sensitive_read(first, EXPIRY_VIEW, pair)
    wire.clean(wire.request(first, "GET", EMAIL_VIEW, pair=pair), 403)

    digest, _ = wire.digests(pair)
    query(f"""UPDATE fw_recent_password SET confirmed_ms=now_ms-300001, expires_ms=now_ms-1
        FROM fw_sessions s, (SELECT floor(extract(epoch FROM clock_timestamp())*1000)::bigint AS now_ms) clock
        WHERE s.id=fw_recent_password.session_id AND s.session_digest='{digest}'""")
    wire.clean(wire.request(first, "GET", EXPIRY_VIEW, pair=pair), 403)
    assert session_state(pair) == before
    wire.clean(confirm(first, pair, password), 303, EMAIL_VIEW)
    query(f"UPDATE public.fw_accounts SET credential_revision=2 WHERE email_key='{email}'")
    wire.clean(wire.request(second, "GET", EMAIL_VIEW, pair=pair), 403)
    wire.clean(wire.request(second, "GET", "/account", pair=pair), 200)

    reset_admission()
    wire.clean(confirm(first, pair, password), 303, EMAIL_VIEW)
    assert receipt(pair) == "sign_in_email|1|2|300000"
    cleared = wire.request(second, "POST", "/logout", pair=pair, form={"_token": pair["csrf"]})
    wire.pair_redirect(cleared, "/login", clear=True)
    assert not receipt(pair) and not session_state(pair)
    wire.clean(wire.request(first, "GET", EMAIL_VIEW, pair=pair), 403)

    wire.clean(confirm(first, sibling, password), 303, EMAIL_VIEW)
    assert receipt(sibling) == "sign_in_email|1|2|300000"
    apply_recovery_credential(email)
    wire.clean(wire.request(second, "GET", EMAIL_VIEW, pair=sibling), 403)
    wire.clean(confirm(second, sibling, other_password), 403)
    reset_admission()
    replaced = login(second, email, other_password)
    wire.clean(wire.request(first, "GET", EMAIL_VIEW, pair=replaced), 403)
    wire.clean(confirm(first, replaced, other_password), 303, EMAIL_VIEW)
    assert receipt(replaced) == "sign_in_email|2|3|300000"


def blocked_by(pid, *, relation):
    assert relation in {"fw_login_buckets", "fw_recent_password"}
    deadline = time.monotonic() + 4
    while time.monotonic() < deadline:
        blocked = catalog.psql("ADMIN", f"""SELECT count(*) FROM pg_stat_activity a
            WHERE a.usename='framework_account_recent' AND datname=current_database()
              AND {pid}=ANY(pg_blocking_pids(a.pid))
              AND EXISTS (SELECT FROM pg_locks l WHERE l.pid=a.pid AND l.granted
                  AND l.relation='public.{relation}'::regclass AND l.mode='RowExclusiveLock')""")
        if blocked == "1":
            return
        time.sleep(.01)
    raise AssertionError("confirmation did not reach the intended database barrier")


def stale_confirmation(port, email, password, pair):
    query("""CREATE FUNCTION public.pause_recent_admission() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN PERFORM pg_advisory_xact_lock(47105, 1); RETURN NULL; END $$;
        CREATE TRIGGER pause_recent_admission AFTER INSERT OR UPDATE ON public.fw_login_buckets
        FOR EACH ROW EXECUTE FUNCTION public.pause_recent_admission()""")
    try:
        before = session_state(pair)
        with ThreadPoolExecutor() as threads:
            with storage.holding("DO $$ BEGIN PERFORM pg_advisory_xact_lock(47105,1); END $$") as pid:
                pending = threads.submit(confirm, port, pair, password)
                blocked_by(pid, relation="fw_login_buckets")
                query(f"UPDATE fw_accounts SET credential_revision=2 WHERE email_key='{email}'")
            wire.clean(pending.result(), 403)
        assert session_state(pair) == before and not receipt(pair)
    finally:
        query("""DROP TRIGGER pause_recent_admission ON public.fw_login_buckets;
            DROP FUNCTION public.pause_recent_admission()""")


def unknown_confirmation(exe, env, pair, password):
    query("""CREATE FUNCTION public.pause_recent_commit() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN PERFORM pg_advisory_xact_lock(47105, 2); RETURN NULL; END $$;
        CREATE TRIGGER pause_recent_commit AFTER INSERT ON public.fw_recent_password
        FOR EACH ROW EXECUTE FUNCTION public.pause_recent_commit()""")
    try:
        before = session_state(pair)
        with owned_gate() as gate:
            endpoint = Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent / "ack"
            proxied = dict(env, FRAMEWORK_ACCOUNTS_DATABASE_URL=uri("framework_account", socket=endpoint),
                           FRAMEWORK_ACCOUNTS_RECENT_DATABASE_URL=uri("framework_account_recent", socket=endpoint))
            with wire.server(*ENABLE, env=proxied, exe=exe) as port, ThreadPoolExecutor() as threads:
                with storage.holding("DO $$ BEGIN PERFORM pg_advisory_xact_lock(47105,2); END $$") as pid:
                    pending = threads.submit(confirm, port, pair, password)
                    blocked_by(pid, relation="fw_recent_password")
                    assert not receipt(pair)
                    gate.armed.set()
                assert gate.confirmed.wait(3) and gate.selected == 1, "receipt COMMIT acknowledgement was not intercepted"
                assert receipt(pair) == "sign_in_email|1|2|300000" and session_state(pair) == before
                gate.release.set()
                wire.clean(pending.result(), 503)
                assert receipt(pair) == "sign_in_email|1|2|300000" and session_state(pair) == before
    finally:
        query("""DROP TRIGGER pause_recent_commit ON public.fw_recent_password;
            DROP FUNCTION public.pause_recent_commit()""")


def separate_data_role(exe, env, email, password):
    catalog.psql("ADMIN", """CREATE ROLE framework_recent_data LOGIN;
        GRANT CONNECT ON DATABASE framework_test TO framework_recent_data""")
    query("""CREATE TABLE public.recent_probe_entries (actor_id bigint PRIMARY KEY, value bigint NOT NULL);
        CREATE SEQUENCE public.recent_probe_writes;
        GRANT USAGE ON SCHEMA public TO framework_recent_data;
        GRANT SELECT (id,active,generation,credential_revision), UPDATE (lock_slot)
          ON public.fw_accounts TO framework_recent_data;
        GRANT SELECT, UPDATE (recipient_lock) ON public.fw_sessions TO framework_recent_data;
        GRANT SELECT, UPDATE (floor_ms) ON public.fw_session_gate TO framework_recent_data;
        GRANT SELECT ON public.fw_recent_password TO framework_recent_data;
        GRANT SELECT, INSERT, UPDATE (value) ON public.recent_probe_entries TO framework_recent_data;
        GRANT USAGE ON SEQUENCE public.recent_probe_writes TO framework_recent_data;
        CREATE FUNCTION public.recent_probe_expire() RETURNS trigger LANGUAGE plpgsql AS $$
        DECLARE expiry bigint;
        BEGIN
          SELECT max(r.expires_ms) INTO expiry FROM public.fw_recent_password r
            JOIN public.fw_sessions s ON s.id=r.session_id WHERE s.account_id=NEW.actor_id;
          PERFORM nextval('public.recent_probe_writes');
          PERFORM pg_catalog.pg_sleep(greatest(0, expiry -
            floor(extract(epoch FROM clock_timestamp())*1000)::bigint + 20)::double precision / 1000);
          RETURN NULL;
        END $$;
        CREATE TRIGGER recent_probe_expire AFTER INSERT ON public.recent_probe_entries
          FOR EACH ROW EXECUTE FUNCTION public.recent_probe_expire()""")
    connection = uri("framework_recent_data")
    os.environ["FRAMEWORK_TEST_RECENT_DATA_URI"] = connection
    catalog.psql("RECENT_DATA", "INSERT INTO public.fw_recent_password DEFAULT VALUES", error="42501")
    catalog.psql("RECENT_DATA", "UPDATE public.fw_recent_password SET purpose='sign_in_email'", error="42501")
    catalog.psql("RECENT_DATA", "SELECT verifier FROM public.fw_accounts", error="42501")
    env = dict(env, FRAMEWORK_TEST_RECENT_DATA_DATABASE_URL=connection)
    with wire.server(*ENABLE, exe=exe, env=env) as port:
        pair = login(port, email, password)
        wire.clean(wire.request(port, "GET", "/fixture/recent", pair=pair), 403)
        def change():
            return wire.request(port, "POST", "/fixture/recent/change", pair=pair, form={"_token": pair["csrf"]})
        wire.clean(change(), 403)
        wire.clean(confirm(port, pair, password), 303, EMAIL_VIEW)
        assert b"<p>0</p>" in sensitive_read(port, "/fixture/recent", pair)
        digest, _ = wire.digests(pair)
        query(f"""UPDATE fw_recent_password SET confirmed_ms=now_ms-298100, expires_ms=now_ms+1900
            FROM fw_sessions s, (SELECT floor(extract(epoch FROM clock_timestamp())*1000)::bigint AS now_ms) clock
            WHERE s.id=fw_recent_password.session_id AND s.session_digest='{digest}'""")
        wire.clean(change(), 403)
        assert query("SELECT last_value,is_called FROM public.recent_probe_writes") == "1|t"
        assert query("SELECT count(*) FROM public.recent_probe_entries") == "0"
        wire.clean(wire.request(port, "GET", "/fixture/recent", pair=pair), 403)
        query("DROP TRIGGER recent_probe_expire ON public.recent_probe_entries")
        wire.clean(confirm(port, pair, password), 303, EMAIL_VIEW)
        wire.clean(change(), 303, "/fixture/recent")
        assert b"<p>1</p>" in sensitive_read(port, "/fixture/recent", pair)
    print("Separate data login could not attest; witnessed an expired protected write roll back and a fresh write commit.")


def main():
    executable, setup = [str(Path(value).resolve()) for value in sys.argv[1:3]]
    listener = str(Path(sys.argv[4]).resolve()) if len(sys.argv) == 5 else executable
    env, email, password = wire.owned_setup(executable, setup, "recent@example.test")
    other = secrets.token_urlsafe(32)
    assert catalog.setup("other@example.test", other.encode())[0] == 0
    with wire.server("--accounts", "--port=0", exe=executable, env=env) as port:
        assert wire.request(port, "GET", EMAIL_VIEW)[0] == 404
    reports = json.loads(subprocess.check_output(
        [executable, "inspect", "--recent-password", "--json"], env=env, timeout=8))
    declared = {(row["method"], row["path"]) for row in reports["data"]["routes"]}
    assert {("GET", EMAIL_FORM), ("POST", EMAIL_FORM), ("GET", EMAIL_VIEW), ("GET", EXPIRY_VIEW)} <= declared
    env.pop("FRAMEWORK_ACCOUNTS_RECENT_DATABASE_URL", None)
    recent = install(executable, sys.argv[3], env)
    with wire.server(*ENABLE, exe=listener, env=recent) as first, wire.server(*ENABLE, exe=listener, env=recent) as second:
        lifecycle(first, second, email, password, other)

    assert catalog.setup("candidate@example.test", b"initial-disabled-profile")[0] == 0
    query(f"UPDATE public.fw_accounts SET verifier='{V2}' WHERE email_key='candidate@example.test'")
    with wire.server(*ENABLE, "--account-passwords=mixed", exe=listener, env=recent) as port:
        pair = login(port, "candidate@example.test", "disposable+candidate")
        wire.clean(confirm(port, pair, "disposable+candidate"), 303, EMAIL_VIEW)
        assert receipt(pair) == "sign_in_email|1|1|300000"
    barrier_email = "barrier@example.test"
    barrier_password = secrets.token_urlsafe(32)
    assert catalog.setup(barrier_email, barrier_password.encode())[0] == 0
    with wire.server(*ENABLE, exe=listener, env=recent) as port:
        barrier_pair = login(port, barrier_email, barrier_password)
        stale_confirmation(port, barrier_email, barrier_password, barrier_pair)
    unknown_confirmation(listener, recent, barrier_pair, barrier_password)
    print("Recent password confirmation rejected stale evidence and withheld the redirect after a lost commit acknowledgement.")
    if len(sys.argv) == 5:
        probe_email = "recent-data@example.test"
        probe_password = secrets.token_urlsafe(32)
        assert catalog.setup(probe_email, probe_password.encode())[0] == 0
        separate_data_role(listener, recent, probe_email, probe_password)
    print("Recent password confirmation verified independent sessions, purposes, expiry, credential changes, logout and mixed reads.")


if __name__ == "__main__":
    main()
