"""Owned PostgreSQL and independent account listeners for opt-in rehash."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import os
from pathlib import Path
import re
import secrets
import sys
import time
from urllib.parse import urlencode

from account_commit_gate import owned_gate
import test_account_catalog as catalog
import test_account_wire as wire
import test_storage_processes as storage

# Public four-pass vector for the disposable password "disposable+candidate".
V2 = "fw-argon2id-v2$AgICAgICAgICAgICAgICAg$rDsNZfCMFOteS71I6o32FThEPvLTausjGWpoUmaBF5c"
PROMOTE = ("--accounts", "--account-passwords=promote", "--port=0")
MIXED = ("--accounts", "--account-passwords=mixed", "--port=0")


def new_pair(port):
    return wire.pair_redirect(wire.request(port, "GET", "/login"), "/login")


def sign_in(port, email, password, pair=None):
    pair = pair if pair is not None else new_pair(port)
    form = {"_token": pair["csrf"], "email": email, "password": password}
    return wire.request(port, "POST", "/login", pair=pair, form=form)


def profile(email):
    assert email in ("rehash@example.test", "race@example.test", "reset@example.test",
                     "saturated@example.test", "contended@example.test")
    return catalog.psql("MIGRATION", f"""SELECT split_part(verifier,'$',1),generation,credential_revision
        FROM public.fw_accounts WHERE email_key='{email}'""")


def uri(user, socket=None, database="framework_test"):
    return "postgresql:///?" + urlencode({
        "host": socket or os.environ["FRAMEWORK_TEST_SOCKET"], "user": user, "dbname": database})


def retained_pair(pair):
    session, csrf = wire.digests(pair)
    return catalog.psql("MIGRATION", f"""SELECT id FROM fw_sessions
        WHERE session_digest='{session}' AND csrf_digest='{csrf}' AND account_id IS NULL""")


def reset_admission():
    storage.sql("""TRUNCATE fw_login_buckets;
        UPDATE fw_login_gate SET physical=0, floor_ms=0""")


def blocked_by(pid):
    deadline = time.monotonic() + 4
    while time.monotonic() < deadline:
        seen = catalog.psql("ADMIN", f"""SELECT count(*) FROM pg_stat_activity
            WHERE usename='framework_account_rehash' AND datname=current_database()
              AND {pid}=ANY(pg_blocking_pids(pg_stat_activity.pid))""")
        if seen == "1":
            return
        time.sleep(.01)
    raise AssertionError("promotion listener did not reach its database lock")


def install_role(sql_file, env, executable):
    catalog.psql("ADMIN", """CREATE ROLE framework_account_rehash LOGIN;
        GRANT CONNECT ON DATABASE framework_test TO framework_account_rehash""")
    catalog.psql("ADMIN", """CREATE ROLE framework_account_recovery LOGIN;
        GRANT CONNECT ON DATABASE framework_test TO framework_account_recovery""")
    os.environ["FRAMEWORK_TEST_RECOVERY_URI"] = uri("framework_account_recovery")
    catalog.psql("MIGRATION", """GRANT USAGE ON SCHEMA public TO framework_account_recovery;
        GRANT SELECT (id,email_key,active,generation,credential_revision),
              UPDATE (lock_slot,verifier,generation,credential_revision)
        ON public.fw_accounts TO framework_account_recovery""")
    promotion_uri = uri("framework_account_rehash")
    os.environ["FRAMEWORK_TEST_REHASH_URI"] = promotion_uri
    added = dict(env, FRAMEWORK_ACCOUNTS_REHASH_DATABASE_URL=promotion_uri)
    wire.refused(PROMOTE, added, 5, "Account services unavailable", exe=executable)
    catalog.psql("MIGRATION", sql_file.read_text())
    return added


def separate_listener_logins(executable, listener, promotion):
    wrongly_primary = dict(promotion,
        FRAMEWORK_ACCOUNTS_DATABASE_URL=promotion["FRAMEWORK_ACCOUNTS_REHASH_DATABASE_URL"])
    for flags in (("--accounts", "--port=0"), MIXED, PROMOTE):
        wire.refused(flags, wrongly_primary, 2, "Invalid account configuration", exe=executable)
    encoded = wrongly_primary["FRAMEWORK_ACCOUNTS_DATABASE_URL"].replace("framework_account_rehash",
                                                                        "framework%5Faccount%5Frehash")
    wire.refused(MIXED, dict(wrongly_primary, FRAMEWORK_ACCOUNTS_DATABASE_URL=encoded),
                 2, "Invalid account configuration", exe=executable)

    catalog.psql("ADMIN", """CREATE ROLE framework_account_custom LOGIN INHERIT;
        GRANT CONNECT ON DATABASE framework_test TO framework_account_custom;
        GRANT framework_account TO framework_account_custom""")
    custom = dict(promotion, FRAMEWORK_ACCOUNTS_DATABASE_URL=uri("framework_account_custom"))
    for flags in (("--accounts", "--port=0"), MIXED):
        with wire.server(*flags, env=custom, exe=listener) as port:
            new_pair(port)
    return custom


def restricted_role(email, reset_email):
    assert catalog.psql("REHASH", """SELECT has_column_privilege('public.fw_accounts','verifier','UPDATE'),
        has_column_privilege('public.fw_accounts','credential_revision','UPDATE'),
        has_column_privilege('public.fw_account_rehash_v2','replacement','SELECT'),
        has_column_privilege('public.fw_account_rehash_v2','replacement','UPDATE')""") == "f|f|f|t"
    catalog.psql("ACCOUNT", f"UPDATE public.fw_account_rehash_v2 SET replacement='{V2}'", error="42501")
    catalog.psql("RECOVERY", f"UPDATE public.fw_account_rehash_v2 SET replacement='{V2}'", error="42501")
    catalog.psql("RECOVERY", "SELECT verifier FROM public.fw_accounts", error="42501")
    catalog.psql("REHASH", f"UPDATE public.fw_accounts SET verifier='{V2}'", error="42501")
    catalog.psql("REHASH", "UPDATE public.fw_account_rehash_v2 SET credential_revision=9", error="42501")
    catalog.psql("REHASH", "SELECT replacement FROM public.fw_account_rehash_v2", error="42501")
    catalog.psql("REHASH", "UPDATE public.fw_account_rehash_v2 SET replacement='bad'", error="22023")
    catalog.psql("REHASH", f"UPDATE public.fw_account_rehash_v2 SET replacement='{V2}' WHERE true", error="22023")
    assert profile(email) == profile(reset_email) == "fw-argon2id-v1|1|1"


def stale_view_update(email):
    assert profile(email) == "fw-argon2id-v1|1|1"
    with ThreadPoolExecutor() as threads:
        with storage.holding(f"""UPDATE public.fw_accounts SET credential_revision=2
            WHERE email_key='{email}'""") as pid:
            result = threads.submit(catalog.psql, "REHASH", f"""WITH updated AS (
                UPDATE public.fw_account_rehash_v2 SET replacement='{V2}'
                WHERE email_key='{email}' AND credential_revision=1 RETURNING id
            ) SELECT count(*) FROM updated""")
            blocked_by(pid)
        assert result.result() == "0"
    assert profile(email) == "fw-argon2id-v1|1|2"


@contextmanager
def recovery_reset(email, reset_email):
    # The fixture owner supplies a retained v1 record made by the standard
    # setup adapter. The independent recovery login only receives its actual
    # credential-column grants and cannot read the old verifier.
    record = catalog.psql("MIGRATION", f"SELECT verifier FROM fw_accounts WHERE email_key='{reset_email}'")
    assert re.fullmatch(r"fw-argon2id-v1[$][A-Za-z0-9_-]{22}[$][A-Za-z0-9_-]{43}", record)
    with storage.child([*storage.PSQL, "-U", "framework_account_recovery"], storage.BASE_ENV) as recovery:
        storage.send(recovery, f"""BEGIN; UPDATE public.fw_accounts
            SET verifier='{record}',generation=generation+1,credential_revision=credential_revision+1
            WHERE email_key='{email}' AND active AND generation=1 AND credential_revision=1;
            SELECT pg_backend_pid();""".replace("\n", " "))
        pid = storage.receive(recovery)
        assert pid.isdigit()
        yield int(pid)
        storage.send(recovery, "COMMIT;")
        storage.send(recovery, "\\q")
        assert recovery.wait(timeout=2) == 0


def concurrent_reset(mixed, promote, email, reset_email, password, reset_password):
    pair = new_pair(promote)
    with ThreadPoolExecutor() as threads:
        with recovery_reset(email, reset_email) as pid:
            result = threads.submit(sign_in, promote, email, password, pair)
            blocked_by(pid)
        wire.clean(result.result(), 403)
    assert profile(email) == "fw-argon2id-v1|2|2"
    active = wire.pair_redirect(sign_in(mixed, email, reset_password), "/account")
    assert wire.request(mixed, "GET", "/account", pair=active)[0] == 200
    assert profile(email) == "fw-argon2id-v1|2|2"


def failed_rotation(port, email, password):
    pair = new_pair(port)
    before = retained_pair(pair)
    assert before.isdigit()
    catalog.psql("MIGRATION", """CREATE SEQUENCE public.rehash_stage_witness;
        CREATE FUNCTION public.observe_rehash_stage() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN PERFORM nextval('public.rehash_stage_witness'); RETURN NULL; END $$;
        CREATE TRIGGER rehash_stage_witness AFTER UPDATE OF verifier ON public.fw_accounts
        FOR EACH ROW EXECUTE FUNCTION public.observe_rehash_stage();
        CREATE FUNCTION public.rehash_refuse_session() RETURNS trigger
        LANGUAGE plpgsql AS $$ BEGIN IF NEW.account_id IS NOT NULL THEN RETURN NULL; END IF; RETURN NEW; END $$;
        CREATE TRIGGER rehash_refuse_session BEFORE INSERT ON public.fw_sessions
        FOR EACH ROW EXECUTE FUNCTION public.rehash_refuse_session()""")
    try:
        wire.clean(sign_in(port, email, password, pair), 503)
        assert catalog.psql("MIGRATION", "SELECT last_value,is_called FROM public.rehash_stage_witness") == "1|t"
        assert profile(email) == "fw-argon2id-v1|2|2" and retained_pair(pair) == before
    finally:
        catalog.psql("MIGRATION", """DROP TRIGGER rehash_refuse_session ON public.fw_sessions;
            DROP FUNCTION public.rehash_refuse_session();
            DROP TRIGGER rehash_stage_witness ON public.fw_accounts;
            DROP FUNCTION public.observe_rehash_stage(); DROP SEQUENCE public.rehash_stage_witness""")


def two_promoters(first, second, email, password):
    reset_admission()
    ports = (first, second)
    pairs = tuple(new_pair(port) for port in ports)
    assert profile(email) == "fw-argon2id-v1|1|1"
    # Observe both charges in one fixed admission window, including on slow hosts.
    remaining = 60000 - int(storage.sql("SELECT " + storage.CLOCK)) % 60000
    if remaining < 4000:
        time.sleep(remaining / 1000 + .01)
    with ThreadPoolExecutor() as threads:
        with storage.holding(f"""DO $$ BEGIN PERFORM id FROM fw_accounts
            WHERE email_key='{email}' FOR UPDATE; END $$""") as holder:
            requests = [threads.submit(sign_in, port, email, password, pair)
                        for port, pair in zip(ports, pairs)]
            deadline = time.monotonic() + 4
            while time.monotonic() < deadline:
                blocked = catalog.psql("ADMIN", f"""SELECT count(*) FROM pg_stat_activity a
                    JOIN pg_stat_activity b ON a.pid<>b.pid
                    WHERE a.usename='framework_account_rehash' AND b.usename=a.usename
                      AND {holder}=ANY(pg_blocking_pids(a.pid)) AND a.pid=ANY(pg_blocking_pids(b.pid))
                      AND (SELECT COALESCE(sum(attempts),0) FROM fw_login_buckets)=6""")
                if blocked == "1":
                    break
                time.sleep(.01)
            else:
                raise AssertionError("both independent promoters must charge and reach rotation before release")
        replies = [request.result() for request in requests]
    assert sorted(reply[0] for reply in replies) == [303, 403]
    for port, pair, reply in zip(ports, pairs, replies):
        if reply[0] == 303:
            active = wire.pair_redirect(reply, "/account")
            assert not retained_pair(pair) and wire.request(port, "GET", "/account", pair=active)[0] == 200
        else:
            wire.clean(reply, 403)
            assert retained_pair(pair).isdigit()
    assert profile(email) == "fw-argon2id-v2|1|2"


def saturated_revision(port, email, password):
    catalog.psql("MIGRATION", f"""UPDATE public.fw_accounts
        SET credential_revision=9223372036854775807 WHERE email_key='{email}'""")
    def credential_state():
        return catalog.psql("MIGRATION", f"""SELECT encode(sha256(convert_to(verifier,'UTF8')),'hex'), generation, credential_revision
            FROM public.fw_accounts WHERE email_key='{email}'""")
    before = credential_state()
    pair = new_pair(port)
    anonymous = retained_pair(pair)
    assert anonymous.isdigit()
    wire.clean(sign_in(port, email, "wrong", pair), 403)
    assert retained_pair(pair) == anonymous and credential_state() == before
    active = wire.pair_redirect(sign_in(port, email, password, pair), "/account")
    assert not retained_pair(pair) and credential_state() == before
    assert profile(email) == "fw-argon2id-v1|1|9223372036854775807"
    assert wire.request(port, "GET", "/account", pair=active)[0] == 200


def interrupted_commit(port, email, password):
    pair = new_pair(port)
    predecessor = retained_pair(pair)
    assert predecessor.isdigit()
    def durable_state():
        verifier = catalog.psql("MIGRATION", f"""SELECT encode(sha256(convert_to(verifier,'UTF8')),'hex')
            FROM public.fw_accounts WHERE email_key='{email}'""")
        sessions = catalog.psql("MIGRATION", f"""SELECT s.id,s.generation,s.revision FROM public.fw_sessions s
            JOIN public.fw_accounts a ON a.id=s.account_id WHERE a.email_key='{email}' ORDER BY s.id""")
        return verifier, sessions
    before = durable_state()
    catalog.psql("MIGRATION", """CREATE SEQUENCE public.rehash_commit_attempt;
        GRANT USAGE ON SEQUENCE public.rehash_commit_attempt TO framework_account_rehash;
        CREATE FUNCTION public.rehash_deferred_witness() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            PERFORM pg_catalog.nextval('public.rehash_commit_attempt');
            PERFORM pg_catalog.pg_advisory_xact_lock(682910,2); RETURN NULL;
        END $$;
        CREATE CONSTRAINT TRIGGER rehash_deferred_witness AFTER UPDATE OF verifier ON public.fw_accounts
        DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.rehash_deferred_witness()""")
    try:
        with ThreadPoolExecutor() as threads:
            with storage.holding("DO $$ BEGIN PERFORM pg_advisory_xact_lock(682910,2); END $$") as pid:
                attempt = threads.submit(sign_in, port, email, password, pair)
                blocked_by(pid)
                assert catalog.psql("ADMIN", f"""SELECT pg_terminate_backend(pid) FROM pg_stat_activity
                    WHERE datname=current_database() AND usename='framework_account_rehash'
                    AND {pid}=ANY(pg_blocking_pids(pid)) AND upper(trim(trailing ';' from query))='COMMIT'""") == "t"
            wire.clean(attempt.result(), 503)
        assert profile(email) == "fw-argon2id-v1|2|2" and retained_pair(pair) == predecessor
        assert durable_state() == before
        assert catalog.psql("MIGRATION", "SELECT last_value,is_called FROM public.rehash_commit_attempt") == "1|t"
    finally:
        catalog.psql("MIGRATION", """DROP TRIGGER rehash_deferred_witness ON public.fw_accounts;
            DROP FUNCTION public.rehash_deferred_witness(); DROP SEQUENCE public.rehash_commit_attempt""")


def lost_commit(listener, env, email, password):
    catalog.psql("MIGRATION", """CREATE FUNCTION public.rehash_commit_barrier() RETURNS trigger
        LANGUAGE plpgsql AS $$ BEGIN
            IF pg_catalog.current_setting('statement_timeout') <> '3s'
               OR pg_catalog.current_setting('lock_timeout') <> '1s' THEN
                RAISE EXCEPTION 'Promotion did not inherit runtime statement bounds';
            END IF;
            PERFORM pg_catalog.pg_advisory_xact_lock(682910,1); RETURN NULL; END $$;
        CREATE TRIGGER rehash_commit_barrier AFTER UPDATE OF verifier ON public.fw_accounts
        FOR EACH ROW EXECUTE FUNCTION public.rehash_commit_barrier()""")
    try:
        with owned_gate() as gate:
            endpoint = Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent / "ack"
            proxied = dict(env, FRAMEWORK_ACCOUNTS_DATABASE_URL=uri("framework_account", endpoint),
                           FRAMEWORK_ACCOUNTS_REHASH_DATABASE_URL=uri("framework_account_rehash", endpoint))
            with wire.server(*PROMOTE, exe=listener, env=proxied) as port, ThreadPoolExecutor() as threads:
                pair = new_pair(port)
                assert retained_pair(pair).isdigit()
                with storage.holding("DO $$ BEGIN PERFORM pg_advisory_xact_lock(682910,1); END $$") as pid:
                    result = threads.submit(sign_in, port, email, password, pair)
                    blocked_by(pid)
                    gate.armed.set()
                assert gate.confirmed.wait(3), "promotion COMMIT acknowledgement was not intercepted"
                assert gate.selected == 1 and profile(email) == "fw-argon2id-v2|2|3"
                def committed_sessions():
                    return catalog.psql("MIGRATION", """SELECT count(*),max(s.id)
                        FROM public.fw_sessions s JOIN public.fw_accounts a ON a.id=s.account_id
                        WHERE a.email_key='race@example.test' AND s.generation=2""")
                durable = committed_sessions()
                assert durable.startswith("2|")
                assert not retained_pair(pair)
                gate.release.set()
                wire.clean(result.result(), 503)
                assert profile(email) == "fw-argon2id-v2|2|3"
                assert committed_sessions() == durable and not retained_pair(pair)
                assert not gate.errors
    finally:
        catalog.psql("MIGRATION", """DROP TRIGGER rehash_commit_barrier ON public.fw_accounts;
            DROP FUNCTION public.rehash_commit_barrier()""")


def main():
    executable, setup = (str(Path(path).resolve()) for path in sys.argv[1:3])
    listener = str(Path(sys.argv[4]).resolve()) if len(sys.argv) == 5 else executable
    env, email, password = wire.owned_setup(executable, setup, "rehash@example.test")
    race_email, race_password = "race@example.test", secrets.token_urlsafe(32)
    assert catalog.setup(race_email, race_password.encode())[0] == 0
    reset_email, reset_password = "reset@example.test", secrets.token_urlsafe(32)
    assert catalog.setup(reset_email, reset_password.encode())[0] == 0
    saturated_email, saturated_password = "saturated@example.test", secrets.token_urlsafe(32)
    assert catalog.setup(saturated_email, saturated_password.encode())[0] == 0
    contended_email, contended_password = "contended@example.test", secrets.token_urlsafe(32)
    assert catalog.setup(contended_email, contended_password.encode())[0] == 0
    assert profile(email) == "fw-argon2id-v1|1|1"
    wire.refused(PROMOTE, env, 2, "Invalid account configuration", exe=executable)
    wire.refused(PROMOTE, dict(env, FRAMEWORK_ACCOUNTS_REHASH_DATABASE_URL=uri("framework_account")),
                 2, "Invalid account configuration", exe=executable)
    wire.refused(PROMOTE, dict(env, FRAMEWORK_ACCOUNTS_REHASH_DATABASE_URL=uri(
        "framework_account_rehash", database="other_database")), 2, "Invalid account configuration", exe=executable)
    wire.refused(("--account-passwords=mixed", "--port=0"), env, 2, "Invalid account configuration", exe=executable)
    with wire.server(*MIXED, exe=listener, env=env) as mixed:
        active = wire.pair_redirect(sign_in(mixed, email, password), "/account")
        assert profile(email) == "fw-argon2id-v1|1|1"
        assert wire.request(mixed, "GET", "/account", pair=active)[0] == 200
        promotion = install_role(Path(sys.argv[3]), env, executable)
        promotion = separate_listener_logins(executable, listener, promotion)
        restricted_role(email, reset_email)
        stale_view_update(reset_email)
        with wire.server(*PROMOTE, exe=listener, env=promotion) as promote:
            pair = new_pair(promote)
            before = retained_pair(pair)
            assert before.isdigit()
            wire.clean(sign_in(promote, email, "wrong", pair), 403)
            assert profile(email) == "fw-argon2id-v1|1|1" and retained_pair(pair) == before
            upgraded = wire.pair_redirect(sign_in(promote, email, password, pair), "/account")
            assert profile(email) == "fw-argon2id-v2|1|2"
            assert wire.request(mixed, "GET", "/account", pair=active)[0] == 200
            assert wire.request(mixed, "GET", "/account", pair=upgraded)[0] == 200
            newer = wire.pair_redirect(sign_in(mixed, email, password), "/account")
            assert wire.request(mixed, "GET", "/account", pair=newer)[0] == 200
            assert profile(email) == "fw-argon2id-v2|1|2"
            with wire.server("--accounts", "--port=0", exe=listener, env=env) as legacy:
                wire.clean(sign_in(legacy, email, password), 403)
            reset_admission()
            concurrent_reset(mixed, promote, race_email, reset_email, race_password, reset_password)
            failed_rotation(promote, race_email, reset_password)
            interrupted_commit(promote, race_email, reset_password)
            saturated_revision(promote, saturated_email, saturated_password)
            with wire.server(*PROMOTE, exe=listener, env=promotion) as other_promoter:
                two_promoters(promote, other_promoter, contended_email, contended_password)
        lost_commit(listener, promotion, race_email, reset_password)
        wire.pair_redirect(sign_in(mixed, race_email, reset_password), "/account")
        assert profile(race_email) == "fw-argon2id-v2|2|3"
        # The dedicated login is an authority for a single eligible password,
        # even without a listener. Once promoted, that row cannot be changed again.
        raw = f"""WITH updated AS (
            UPDATE public.fw_account_rehash_v2 SET replacement='{V2}'
            WHERE email_key='{reset_email}' RETURNING id
        ) SELECT count(*) FROM updated"""
        assert catalog.psql("REHASH", raw) == "1"
        assert catalog.psql("REHASH", raw) == "0"
        assert profile(reset_email) == "fw-argon2id-v2|1|3"
        wire.pair_redirect(sign_in(mixed, reset_email, "disposable+candidate"), "/account")
    print("Verified separate promotion bindings, custom ordinary logins and stale credential rejection after reset.")
    print("At maximum revision, ordinary verified login rotated the session without rewriting the credential.")
    print("Two independently blocked promoters produced one rotation and one stale-snapshot denial.")
    print("Interrupted a deferred COMMIT once and verified the retained verifier, anonymous session and prior authenticated sessions.")
    print("Observed and rolled back a staged upgrade before COMMIT, then independently confirmed a committed upgrade with lost acknowledgement.")


if __name__ == "__main__":
    main()
