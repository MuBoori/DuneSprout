"""Real scoped account operations and independent observations in the owned PG cluster."""
from contextlib import ExitStack
from dataclasses import dataclass, replace
from pathlib import Path
import base64
import hashlib
import json
import re
import secrets
import time
import sys
import unittest

import test_account_catalog as catalog
import test_storage_processes as w


@dataclass(frozen=True, repr=False)
class StoredSession:
    id: int
    session_digest: str
    csrf_digest: str


def stored_session(authenticated):
    binding = "IS NOT NULL" if authenticated else "IS NULL"
    row = w.sql(f"SELECT json_build_array(id, session_digest, csrf_digest) FROM fw_sessions WHERE account_id {binding}")
    if not row:
        return None
    try:
        identifier, session_digest, csrf_digest = json.loads(row)
    except ValueError:
        raise AssertionError("unexpected stored session row shape") from None
    return StoredSession(identifier, session_digest, csrf_digest)


def confirms_rotation(predecessor, held, current):
    if held is None or current != held or held.id <= predecessor.id:
        return False
    canonical = r"[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]"
    return all(re.fullmatch(canonical, digest) for digest in (held.session_digest, held.csrf_digest)) and (
        held.session_digest != predecessor.session_digest and held.csrf_digest != predecessor.csrf_digest)


class AccountFixture(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        catalog.require_owned_environment()
        catalog.cli("migrate", executable=Path(sys.argv[2]).resolve())
        catalog.install_accounts()
        catalog.SETUP = Path(sys.argv[3]).resolve()
        cls.secret = secrets.token_hex(24)
        assert catalog.setup("fixture@example.test", cls.secret.encode())[0] == 0

    def setUp(self):
        w.sql("TRUNCATE fw_sessions, fw_form_buckets; UPDATE fw_form_gate SET physical=0,floor_ms=0; "
              "UPDATE fw_session_gate SET physical=0,floor_ms=0")
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.worker = self.stack.enter_context(w.child([w.EXE], w.BASE_ENV))
        self.assertEqual(w.receive(self.worker), "READY")

    def call(self, action):
        return w.call(self.worker, action)

    def effects(self):
        return w.sql("""SELECT physical,(SELECT count(*) FROM fw_sessions),
          (SELECT coalesce(sum(attempts),0) FROM fw_form_buckets) FROM fw_session_gate""")

    def seed(self, auth):
        def digest(brand):
            purpose = ("framework.accounts." + brand + ".v1").encode()
            data = b"framework/token/v1/" + bytes([len(purpose)]) + purpose + bytes(32)
            return base64.urlsafe_b64encode(hashlib.sha256(data).digest()).decode().rstrip("=")
        binding = "(SELECT id FROM fw_accounts),1" if auth else "NULL,0"
        idle, absolute = (900000, 28800000) if auth else (600000, 1800000)
        w.sql(f"""INSERT INTO fw_sessions(session_digest,csrf_digest,account_id,generation,revision,
            opened_ms,observed_ms,idle_end_ms,absolute_end_ms)
            SELECT '{digest("session")}','{digest("csrf")}',{binding},1,t,t,t+{idle},t+{absolute}
            FROM (SELECT {w.CLOCK} AS t) clock; UPDATE fw_session_gate SET physical=(SELECT count(*) FROM fw_sessions)""")

    def fill(self, size):
        w.sql(f"""INSERT INTO fw_sessions(session_digest,csrf_digest,generation,revision,opened_ms,
            observed_ms,idle_end_ms,absolute_end_ms) SELECT lpad(to_hex(n),42,'A')||'A',repeat('B',42)||'A',
            0,1,t,t,t+600000,t+1800000 FROM generate_series(1,{size}) n, (SELECT {w.CLOCK} AS t) clock;
            UPDATE fw_session_gate SET physical={size}""")

    def waiter(self, blocker, role, relation=None, mode=None, granted=True):
        relation_filter = "" if relation is None else f"""AND EXISTS (
            SELECT FROM pg_locks l WHERE l.pid=a.pid AND l.relation='{relation}'::regclass
              AND l.mode='{mode}' AND l.granted={str(granted).lower()})"""
        deadline = time.monotonic() + 0.85
        while time.monotonic() < deadline:
            pid = w.sql(f"""SELECT pid FROM pg_stat_activity a WHERE usename='{role}'
                AND datname=current_database() AND wait_event_type='Lock'
                AND {int(blocker)}=ANY(pg_blocking_pids(pid)) {relation_filter}""")
            if pid.isdigit():
                return int(pid)
            time.sleep(0.005)
        self.fail(f"expected {role} waiting for the observed blocker")

    def wait_for_two_session_gate_requests(self):
        deadline = time.monotonic() + 0.9
        while time.monotonic() < deadline:
            if w.sql("""SELECT count(*) FROM pg_stat_activity a WHERE usename='framework_account'
                AND cardinality(pg_blocking_pids(pid))>0 AND EXISTS (SELECT FROM pg_locks l
                WHERE l.pid=a.pid AND l.relation='fw_session_gate'::regclass AND l.granted
                AND l.mode='RowShareLock')""") == "2":
                break
            time.sleep(0.01)
        else:
            self.fail("two real processes must be blocked on the session gate")

    @staticmethod
    def sequence(name):
        value, called = w.sql(f"SELECT last_value,is_called FROM {name}").split("|")
        return int(value) if called == "t" else int(value) - 1


class AccountSessions(AccountFixture):
    def observe_form_charges(self):
        # Committed increments remain observable after an expired bucket is swept.
        w.sql("""CREATE TABLE form_charges (increment bigint NOT NULL);
            GRANT INSERT ON form_charges TO framework_account;
            CREATE FUNCTION observe_form_charge() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                IF TG_OP='UPDATE' AND NEW.expires=OLD.expires THEN
                    INSERT INTO public.form_charges VALUES (NEW.attempts-OLD.attempts);
                ELSE
                    INSERT INTO public.form_charges VALUES (NEW.attempts);
                END IF;
                RETURN NULL;
            END $$;
            CREATE TRIGGER observe_form_charge AFTER INSERT OR UPDATE OF attempts ON fw_form_buckets
                FOR EACH ROW EXECUTE FUNCTION observe_form_charge()""")
        self.addCleanup(w.sql, "DROP TRIGGER observe_form_charge ON fw_form_buckets; "
                        "DROP FUNCTION observe_form_charge(); DROP TABLE form_charges")

    def charged_effects(self):
        return w.sql("""SELECT physical,(SELECT count(*) FROM fw_sessions),
            (SELECT coalesce(sum(increment),0) FROM form_charges) FROM fw_session_gate""")

    def test_authenticated_home(self):
        self.seed(True)
        self.assertEqual((self.call("HOME"), w.sql("SELECT revision FROM fw_sessions")), ("200", "2"))
        self.assertEqual(self.call("PAIR"), "303")
        self.assertEqual(self.effects(), "1|1|0")

    def test_anonymous_redisplay(self):
        self.seed(False)
        self.assertEqual((self.call("PAIR"), self.call("HOME"), self.effects()), ("200", "403", "1|1|0"))

    def test_decoders(self):
        self.assertEqual((self.call("FIELDS"), self.effects()), ("PASS", "0|0|0"))

    def test_real_provider_lease(self):
        self.assertEqual(self.call("HELD"), "BLOCKED")
        self.assertEqual(self.call("PROBE-ISSUE"), "303 4")
        self.seed(False)
        self.assertEqual(self.call("PROBE-PAIR"), "200 5")

    def test_confirmed_charge_survives_cancellation(self):
        self.assertEqual((self.call("CANCEL-AFTER-CHARGE"), self.effects()), ("CANCELLED", "0|0|2"))

    def test_quota_response(self):
        millis = int(w.sql("SELECT " + w.CLOCK))
        remaining = 60000 - millis % 60000
        if remaining < 2000:
            time.sleep(remaining / 1000 + 0.02)
        self.assertEqual(self.call("GET"), "303")
        w.sql("UPDATE fw_form_buckets SET attempts=20 WHERE key LIKE 'q1/p%'")
        self.assertEqual((self.call("QUOTA"), self.effects()), ("LIMITED", "1|1|21"))

    def test_constructor_pool_and_seed(self):
        self.assertEqual(self.call("REOPEN"), "OPEN")
        self.assertEqual(self.call("FOREIGN-POOL"), "REJECTED")
        w.sql("UPDATE fw_form_gate SET generation=2")
        try:
            self.assertEqual(self.call("REOPEN"), "CONFIG")
            self.assertEqual(self.call("FOREIGN-POOL"), "REJECTED")
        finally:
            w.sql("UPDATE fw_form_gate SET generation=1")
        w.sql("UPDATE fw_session_gate SET version=2")
        try:
            self.assertEqual(self.call("REOPEN"), "CONFIG")
        finally:
            w.sql("UPDATE fw_session_gate SET version=1")
        self.assertEqual(self.effects(), "0|0|0")

    def test_last_physical_slot(self):
        self.observe_form_charges()
        self.fill(255)
        second = self.stack.enter_context(w.child([w.EXE], w.BASE_ENV))
        self.assertEqual(w.receive(second), "READY")
        with w.holding("UPDATE fw_session_gate SET floor_ms=floor_ms"):
            tickets = [w.issue(worker, "GET") for worker in (self.worker, second)]
            self.wait_for_two_session_gate_requests()
        results = [w.finish(worker, ticket) for worker, ticket in zip((self.worker, second), tickets)]
        self.assertEqual(sorted(results), ["303", "503"])
        self.assertEqual(self.charged_effects(), "256|256|4")
        self.assertEqual(self.call("GET"), "503")
        self.assertEqual(self.charged_effects(), "256|256|6")

    def test_proof_views(self):
        self.seed(True)
        self.assertEqual((self.call("PROOFS"), self.effects()), ("PASS", "2|2|2"))

    def test_canonical_locked_account(self):
        self.seed(True)
        w.sql("UPDATE fw_accounts SET lock_slot=7")
        try:
            self.assertEqual(self.call("HOME"), "200")
            w.sql("UPDATE fw_accounts SET email_key=upper(email_key)")
            self.assertEqual((self.call("HOME"), w.sql("SELECT revision FROM fw_sessions")), ("403", "2"))
        finally:
            w.sql("UPDATE fw_accounts SET email_key=lower(email_key),lock_slot=0")

    def test_lifetime(self):
        self.assertEqual((self.call("LIFETIME"), self.effects()), ("PASS", "0|0|0"))

    def test_mixed_and_unrelated_cookies(self):
        self.seed(False)
        self.assertEqual((self.call("MIXED"), self.effects()), ("403", "1|1|0"))
        self.assertEqual((self.call("UNRELATED"), self.effects()), ("303", "2|2|2"))

    def test_absolute_cap_and_stale_locked_row(self):
        self.seed(True)
        w.sql(f"UPDATE fw_sessions SET absolute_end_ms=({w.CLOCK})+50000, idle_end_ms=({w.CLOCK})+40000")
        self.assertEqual(self.call("HOME"), "200")
        self.assertEqual(w.sql("SELECT revision,idle_end_ms=absolute_end_ms FROM fw_sessions"), "2|t")
        with w.holding("UPDATE fw_sessions SET revision=revision+1"):
            ticket = w.issue(self.worker, "HOME")
            deadline = time.monotonic() + 0.85
            while time.monotonic() < deadline:
                if w.sql("""SELECT count(*) FROM pg_stat_activity a WHERE usename='framework_account'
                    AND cardinality(pg_blocking_pids(pid))>0 AND EXISTS (SELECT FROM pg_locks l
                    WHERE l.pid=a.pid AND l.relation='fw_sessions'::regclass AND l.granted
                    AND l.mode='RowShareLock')""") == "1":
                    break
                time.sleep(0.01)
            else:
                self.fail("expected service to wait for the exact session lock")
        self.assertEqual(w.finish(self.worker, ticket), "403")
        self.assertEqual(w.sql("SELECT revision FROM fw_sessions"), "3")

    def signal_reservation(self, action):
        w.send(self.worker, action)
        self.assertEqual(w.receive(self.worker), "SPENT" if action == "SPEND" else "LIVE")

    def test_reservation_during_allocation_lock(self):
        self.observe_form_charges()
        for action, status, inserts, totals in [
            ("LIVE", "303 1 2", 1, "1|1|2"), ("SPEND", "503 0 0", 0, "1|1|4")
        ]:
            if action == "SPEND":
                # Exercise cleanup across quota windows without waiting a minute.
                w.sql("UPDATE fw_form_buckets SET expires=60000")
            before = self.sequence("fw_sessions_id_seq")
            with w.child([*w.PSQL, "-U", "framework_admin"], w.BASE_ENV) as gate:
                w.send(gate, "BEGIN; SELECT pg_backend_pid();")
                gate_pid = int(w.receive(gate))
                # Stop the sweep after its gate lock. Queue a known second gate
                # owner before releasing the sweep so allocation must wait. It
                # queues for a table lock: those are granted in order, while a
                # new session may take a released row lock before the queued
                # one wakes, and then never waits.
                with w.holding("LOCK TABLE fw_sessions IN ACCESS EXCLUSIVE MODE") as table_pid:
                    ticket = w.issue(self.worker, "WAIT-ISSUE")
                    sweep_pid = self.waiter(table_pid, "framework_account", "fw_sessions", "AccessShareLock", False)
                    w.send(gate, "LOCK TABLE fw_session_gate IN EXCLUSIVE MODE; SELECT 'LOCKED';")
                    self.assertEqual(self.waiter(sweep_pid, "framework_admin", "fw_session_gate", "ExclusiveLock",
                                                 False), gate_pid)
                self.assertEqual(w.receive(gate), "LOCKED")
                allocation = self.waiter(gate_pid, "framework_account", "fw_session_gate", "RowShareLock", False)
                self.assertEqual(self.sequence("fw_sessions_id_seq"), before)
                self.signal_reservation(action)
                # A lock timeout gives the same answer as a spent reservation,
                # so the allocation must still wait when the gate is released.
                self.assertEqual(self.waiter(gate_pid, "framework_account", "fw_session_gate", "RowShareLock", False),
                                 allocation)
                w.send(gate, "COMMIT;")
                w.send(gate, "\\q")
                self.assertEqual(gate.wait(timeout=2), 0)
            observed = w.finish(self.worker, ticket), self.sequence("fw_sessions_id_seq") - before, self.charged_effects()
            print(f"allocation gate wait {action}: status/proofs/exports, insert attempts, state {observed}")
            self.assertEqual(observed, (status, inserts, totals))
        # Only the final two charges belong to the live quota window.
        self.assertEqual(w.sql("SELECT count(*),min(attempts),max(attempts) FROM fw_form_buckets"), "2|1|1")

    def test_reservation_during_touch_lock(self):
        self.seed(True)
        w.sql("""CREATE SEQUENCE touch_attempt;
          GRANT USAGE ON SEQUENCE touch_attempt TO framework_account;
          CREATE FUNCTION record_touch() RETURNS trigger LANGUAGE plpgsql AS $$
          BEGIN PERFORM nextval('public.touch_attempt'); RETURN NULL; END $$;
          CREATE TRIGGER touch_attempt BEFORE UPDATE ON fw_sessions FOR EACH STATEMENT EXECUTE FUNCTION record_touch()""")
        try:
            for action, status, updates in [("LIVE", "200 1 1", 1), ("SPEND", "503 0 0", 0)]:
                before = self.sequence("touch_attempt")
                with w.holding("DO $$ BEGIN PERFORM id FROM fw_sessions FOR UPDATE; END $$") as holder:
                    ticket = w.issue(self.worker, "WAIT-HOME")
                    touching = self.waiter(holder, "framework_account", "fw_sessions", "RowShareLock")
                    self.assertEqual(self.sequence("touch_attempt"), before)
                    self.signal_reservation(action)
                    # Not a lock timeout: still waiting when the row is released.
                    self.assertEqual(self.waiter(holder, "framework_account", "fw_sessions", "RowShareLock"), touching)
                observed = (w.finish(self.worker, ticket), self.sequence("touch_attempt") - before,
                            w.sql("SELECT revision FROM fw_sessions"), self.effects())
                print(f"touch row wait {action}: status/proofs/exports, update attempts, revision, state {observed}")
                self.assertEqual(observed, (status, updates, "2", "1|1|0"))
        finally:
            w.sql("DROP TRIGGER touch_attempt ON fw_sessions; DROP FUNCTION record_touch(); DROP SEQUENCE touch_attempt")

    def test_inflight_insert_and_subsequent_gate_update(self):
        self.observe_form_charges()
        w.sql("""CREATE FUNCTION pause_insert() RETURNS trigger LANGUAGE plpgsql AS $$
          BEGIN PERFORM pg_advisory_xact_lock(43104); RETURN NEW; END $$;
          CREATE TRIGGER pause_insert BEFORE INSERT ON fw_sessions FOR EACH ROW EXECUTE FUNCTION pause_insert();
          CREATE SEQUENCE count_attempt; GRANT USAGE ON SEQUENCE count_attempt TO framework_account;
          CREATE FUNCTION record_count() RETURNS trigger LANGUAGE plpgsql AS $$
          BEGIN PERFORM nextval('public.count_attempt'); RETURN NEW; END $$;
          CREATE TRIGGER count_attempt BEFORE UPDATE ON fw_session_gate FOR EACH ROW
            WHEN (OLD.physical<>NEW.physical) EXECUTE FUNCTION record_count()""")
        try:
            for action, status, gate_writes, totals in [
                ("LIVE", "303 1 2", 1, "1|1|2"), ("SPEND", "503 0 0", 0, "1|1|4")
            ]:
                before = self.sequence("fw_sessions_id_seq")
                gates = self.sequence("count_attempt")
                with w.holding("DO $$ BEGIN PERFORM pg_advisory_xact_lock(43104); END $$") as holder:
                    ticket = w.issue(self.worker, "WAIT-ISSUE")
                    inserting = self.waiter(holder, "framework_account", "fw_sessions", "RowExclusiveLock")
                    self.assertEqual(self.sequence("fw_sessions_id_seq") - before, 1)
                    self.assertEqual(self.sequence("count_attempt"), gates)
                    self.signal_reservation(action)
                    # Not a lock timeout: still waiting when the insert is released.
                    self.assertEqual(self.waiter(holder, "framework_account", "fw_sessions", "RowExclusiveLock"),
                                     inserting)
                observed = (w.finish(self.worker, ticket), self.sequence("fw_sessions_id_seq") - before,
                            self.sequence("count_attempt") - gates, self.charged_effects())
                print(f"in-flight insert {action}: status/proofs/exports, identity, gate attempts, state {observed}")
                self.assertEqual(observed, (status, 1, gate_writes, totals))
        finally:
            w.sql("DROP TRIGGER pause_insert ON fw_sessions; DROP FUNCTION pause_insert(); "
                  "DROP TRIGGER count_attempt ON fw_session_gate; DROP FUNCTION record_count(); DROP SEQUENCE count_attempt")

    def test_single_sweep(self):
        self.fill(256)
        ids = w.sql("SELECT id FROM fw_sessions ORDER BY id LIMIT 3").splitlines()
        w.sql(f"UPDATE fw_sessions SET opened_ms=0,observed_ms=0,absolute_end_ms=2000,"
              f"idle_end_ms=CASE WHEN id={ids[0]} THEN 1001 ELSE 1000 END WHERE id IN ({','.join(ids)})")
        self.assertEqual(self.call("GET"), "303")
        self.assertEqual(self.effects(), "256|256|2")
        self.assertEqual(w.sql("SELECT id FROM fw_sessions WHERE idle_end_ms<=1001 ORDER BY id").splitlines(),
                         [ids[0], ids[2]])

    def test_late_transaction_failure(self):
        # A deferred constraint trigger runs after the successful allocation callback.
        w.sql("""CREATE SEQUENCE issue_witness;
          CREATE FUNCTION fail_issue() RETURNS trigger LANGUAGE plpgsql AS $$
          BEGIN PERFORM nextval('public.issue_witness'); RAISE EXCEPTION 'fixture'; END $$;
          GRANT USAGE ON SEQUENCE issue_witness TO framework_account;
          CREATE CONSTRAINT TRIGGER fail_issue AFTER INSERT ON fw_sessions DEFERRABLE INITIALLY DEFERRED
          FOR EACH ROW EXECUTE FUNCTION fail_issue()""")
        try:
            self.assertEqual((self.call("ISSUE-FAULT"), self.effects()), ("503 0 0", "0|0|2"))
            self.assertEqual(w.sql("SELECT last_value,is_called FROM issue_witness"), "1|t")
        finally:
            w.sql("DROP TRIGGER fail_issue ON fw_sessions; DROP FUNCTION fail_issue(); DROP SEQUENCE issue_witness")

    def test_read_denials_and_corruption(self):
        self.seed(True)
        self.assertEqual(self.call("HOME"), "200")
        self.assertEqual(w.sql("SELECT revision FROM fw_sessions"), "2")
        for mutate, undo, status in [
            ("UPDATE fw_accounts SET active=false", "UPDATE fw_accounts SET active=true", "403"),
            ("UPDATE fw_accounts SET generation=2", "UPDATE fw_accounts SET generation=1", "403"),
            ("UPDATE fw_sessions SET generation=0", "UPDATE fw_sessions SET generation=1", "503"),
            ("UPDATE fw_sessions SET revision=0", "UPDATE fw_sessions SET revision=2", "503"),
            ("UPDATE fw_sessions SET idle_end_ms=0", "UPDATE fw_sessions SET idle_end_ms=observed_ms+900000", "503"),
            ("UPDATE fw_session_gate SET floor_ms=253402300799999", "UPDATE fw_session_gate SET floor_ms=0", "503"),
            ("UPDATE fw_session_gate SET physical=0", "UPDATE fw_session_gate SET physical=1", "503"),
            ("UPDATE fw_session_gate SET physical=257", "UPDATE fw_session_gate SET physical=1", "503"),
            ("UPDATE fw_sessions SET revision=9223372036854775807", "UPDATE fw_sessions SET revision=2", "503"),
        ]:
            w.sql(mutate)
            try:
                self.assertEqual(self.call("HOME"), status)
            finally:
                w.sql(undo)
        w.sql("UPDATE fw_sessions SET opened_ms=0, observed_ms=1, idle_end_ms=2, absolute_end_ms=3")
        self.assertEqual(self.call("HOME"), "403")
        self.assertEqual(self.call("PAIR"), "403")
        self.assertEqual(self.effects(), "1|1|0")
        self.assertEqual(w.sql("SELECT revision FROM fw_sessions"), "2")

    def test_cookie_free_form_once(self):
        outcome = self.call("GET"), self.effects()
        self.assertEqual(outcome, ("303", "1|1|2"))

    def test_live_and_foreign_reservation(self):
        self.assertEqual((self.call("RESERVATION"), self.effects()), ("REJECTED", "0|0|0"))

    def test_lawful_charge_control(self):
        self.assertEqual((self.call("CONTROL"), self.effects()), ("ADMIT", "0|0|2"))


class AccountTransactions(AccountFixture):
    def setUp(self):
        super().setUp()
        # Multi-attempt assertions count the fixed window actually charged.
        remaining = 60000 - int(w.sql("SELECT " + w.CLOCK)) % 60000
        if remaining < 4000:
            time.sleep(remaining / 1000 + 0.01)
        w.sql("TRUNCATE fw_login_buckets; UPDATE fw_login_gate SET physical=0,floor_ms=0")
        self.addCleanup(lambda: w.sql("UPDATE fw_accounts SET active=true,generation=1,credential_revision=1"))
        for op in ("insert", "delete", "update"):
            w.sql(f"""CREATE SEQUENCE business_{op};
                GRANT USAGE ON SEQUENCE business_{op} TO framework_account;
                CREATE FUNCTION record_{op}() RETURNS trigger LANGUAGE plpgsql AS $$
                BEGIN PERFORM nextval('public.business_{op}'); RETURN NULL; END $$;
                CREATE TRIGGER record_{op} BEFORE {op} ON fw_sessions
                FOR EACH STATEMENT EXECUTE FUNCTION record_{op}()""")
            self.addCleanup(w.sql, f"DROP TRIGGER record_{op} ON fw_sessions; DROP FUNCTION record_{op}(); "
                                   f"DROP SEQUENCE business_{op}")

    def attempts(self):
        return tuple(self.sequence("business_" + op) for op in ("insert", "delete", "update"))

    def state(self):
        return w.sql("""SELECT physical,(SELECT count(*) FROM fw_sessions),
            (SELECT count(*) FROM fw_sessions WHERE account_id IS NOT NULL),
            (SELECT coalesce(sum(attempts),0) FROM fw_login_buckets) FROM fw_session_gate""")

    def start(self, action, worker=None, password=None):
        worker = worker or self.worker
        ticket = w.issue(worker, action)
        if action.startswith("LOGIN"):
            w.send(worker, self.secret if password is None else password)
        return ticket

    def post(self, action, password=None, worker=None):
        worker = worker or self.worker
        return w.finish(worker, self.start(action, worker, password))

    def replica(self):
        process = self.stack.enter_context(w.child([w.EXE], w.BASE_ENV))
        self.assertEqual(w.receive(process), "READY")
        return process

    def test_rotation_at_capacity(self):
        self.fill(255)
        self.seed(False)
        before = self.attempts()
        predecessor = w.sql("SELECT max(id) FROM fw_sessions")
        observed = self.post("LOGIN"), self.state()
        self.assertEqual(observed, ("303 1 2 1 12", "256|256|1|3"))
        self.assertEqual(self.attempts(), (before[0]+1, before[1]+1, before[2]))
        self.assertEqual(w.sql(f"""SELECT s.id>{int(predecessor)},a.generation=s.generation,s.revision,
            a.credential_revision,idle_end_ms-opened_ms,absolute_end_ms-opened_ms
            FROM fw_sessions s JOIN fw_accounts a ON s.account_id=a.id"""), "t|t|1|1|900000|28800000")
        self.assertEqual(w.call(self.replica(), "PAIR"), "403")

    def test_concurrent_authenticated_home_reads(self):
        self.seed(True)
        workers = [self.worker, self.replica()]
        with w.holding("DO $$ BEGIN PERFORM gate_key FROM fw_session_gate FOR UPDATE; END $$"):
            tickets = [w.issue(worker, "HOME") for worker in workers]
            self.wait_for_two_session_gate_requests()
        self.assertEqual([w.finish(worker, ticket) for worker, ticket in zip(workers, tickets)], ["200", "200"])
        inserts, deletes, touches = self.attempts()
        self.assertEqual((inserts, deletes, self.state()), (1, 0, "1|1|1|0"))
        self.assertIn(touches, (1, 2))
        self.assertEqual(w.sql("""SELECT revision,observed_ms>opened_ms,
            idle_end_ms=least(observed_ms+900000,absolute_end_ms) FROM fw_sessions"""), f"{1 + touches}|t|t")

    def test_logout_once(self):
        self.seed(True)
        self.assertEqual(self.post("LOGOUT"), "303 1 0 0 7")
        self.assertEqual(self.state(), "0|0|0|0")
        self.assertEqual(self.post("LOGOUT", worker=self.replica()), "403 0 0 0 3")
        self.assertEqual(self.attempts(), (1, 1, 0))

    def test_fresh_logout_after_definite_denial(self):
        self.seed(True)
        # Exercise the user recovery steps after a definite refusal using a
        # rejected form field. This sequential case does not schedule a race.
        reply = self.post("LOGOUT-FIELD")
        self.assertTrue(reply.startswith("403 0 0 "), "denied logout produced a clear receipt")
        self.assertEqual((self.state(), self.attempts()), ("1|1|1|0", (1, 0, 0)))
        self.assertEqual(self.call("HOME"), "200")
        self.assertEqual(w.sql("SELECT revision FROM fw_sessions"), "2")
        self.assertEqual(self.post("LOGOUT"), "303 1 0 0 7")
        self.assertEqual((self.state(), self.attempts()), ("0|0|0|0", (1, 1, 1)))
        self.assertEqual(w.call(self.replica(), "HOME"), "403")

    def test_credentials(self):
        self.seed(False)
        for index, (action, password) in enumerate([
            ("LOGIN", "incorrect"), ("LOGIN-UNKNOWN", "disposable+dummy"),
            ("LOGIN", self.secret), ("LOGIN", self.secret)]):
            if index == 2:
                w.sql("UPDATE fw_accounts SET active=false")
            if index == 3:
                w.sql("CREATE TABLE saved_record AS SELECT verifier FROM fw_accounts")
                self.addCleanup(w.sql, "UPDATE fw_accounts SET verifier=(SELECT verifier FROM saved_record); DROP TABLE saved_record")
                w.sql("UPDATE fw_accounts SET active=true,verifier='malformed'")
            with self.subTest(index=index):
                self.assertEqual((self.post(action, password), self.state()),
                                 ("403 0 0 1 8", f"1|1|0|{3*(index+1)}"))
        self.assertEqual(self.attempts(), (1,0,0))

    def test_bindings(self):
        for auth, method in [(False,"LOGIN"), (True,"LOGOUT")]:
            w.sql("TRUNCATE fw_sessions; UPDATE fw_session_gate SET physical=0,floor_ms=0")
            self.seed(auth)
            for suffix in ("MISSING", "FIELD", "COMPANION", "NO-PAIR", "NO-COMPANION", "FOREIGN-SESSION"):
                with self.subTest(method=method, suffix=suffix):
                    self.assertEqual(self.post(method+"-"+suffix).split()[:4], ["403","0","0","0"])
                    self.assertEqual(self.state(), f"1|1|{int(auth)}|0")
            self.assertEqual(self.attempts(), (1+int(auth),0,0))
            if auth:
                self.assertEqual(self.post("LOGOUT"), "303 1 0 0 7")
                self.assertEqual((self.attempts(), self.state()), ((2,1,0), "0|0|0|0"))

    def test_anonymous_expiry_precedes_charge(self):
        self.seed(False)
        w.sql("UPDATE fw_sessions SET opened_ms=0,observed_ms=0,idle_end_ms=1,absolute_end_ms=2")
        before = self.attempts()
        self.assertEqual(self.post("LOGIN"), "403 0 0 0 7")
        self.assertEqual((self.attempts(), self.state()), (before,"1|1|0|0"))

    def test_concurrent_login(self):
        self.seed(False)
        workers = [self.worker, self.replica()]
        tickets = [self.start("LOGIN-WAIT", worker) for worker in workers]
        for worker in workers:
            self.assertEqual(w.receive(worker), "VERIFY")
        self.assertEqual(self.state(), "1|1|0|6")
        for worker in workers:
            w.send(worker,"GO")
        results = sorted(w.finish(worker,ticket) for worker,ticket in zip(workers,tickets))
        self.assertEqual(results, ["303 1 2 1 12","403 0 0 1 12"])
        print(f"replicas A/B reached VERIFY before release; results {results}, durable state {self.state()}")
        self.assertEqual((self.attempts(), self.state()), ((2,1,0), "1|1|1|6"))

    def test_candidate_profile_is_disabled(self):
        self.seed(False)
        # Independent OpenSSL four-pass vector for the disposable fixture password.
        candidate = "fw-argon2id-v2$AgICAgICAgICAgICAgICAg$rDsNZfCMFOteS71I6o32FThEPvLTausjGWpoUmaBF5c"
        w.sql("CREATE TABLE rehash_fixture_backup AS SELECT verifier FROM fw_accounts")
        self.addCleanup(w.sql, "UPDATE fw_accounts SET verifier=(SELECT verifier FROM rehash_fixture_backup); "
                        "DROP TABLE rehash_fixture_backup")
        w.sql(f"UPDATE fw_accounts SET verifier='{candidate}'")
        before = self.attempts()
        self.assertEqual(self.post("LOGIN", "disposable+candidate"), "403 0 0 1 8")
        self.assertEqual((self.attempts(), self.state()), (before, "1|1|0|3"))
        self.assertEqual(w.sql(f"""SELECT verifier='{candidate}', generation, credential_revision
            FROM fw_accounts"""), "t|1|1")

    def test_credential_change_during_verification(self):
        self.seed(False)
        ticket = self.start("LOGIN-WAIT")
        self.assertEqual(w.receive(self.worker), "VERIFY")
        self.assertEqual(self.state(), "1|1|0|3")
        w.sql("UPDATE fw_accounts SET credential_revision=credential_revision+1")
        w.send(self.worker,"GO")
        self.assertEqual(w.finish(self.worker,ticket),"403 0 0 1 12")
        self.assertEqual(self.attempts(), (1,0,0))

    def test_storage_failure(self):
        self.seed(False)
        w.sql("UPDATE fw_session_gate SET floor_ms=253402300799999")
        self.assertEqual((self.post("LOGIN"),self.state()), ("503 0 0 0 7","1|1|0|0"))

    def test_second_write_failure_and_collision(self):
        self.seed(False)
        for iteration, (event, source, expected) in enumerate([
            ("DELETE", "RAISE EXCEPTION 'fixture';", (1,1,0)),
            ("DELETE", "RETURN NULL;", (1,1,0)),
            ("INSERT", "NEW.session_digest := (SELECT session_digest FROM public.fw_sessions LIMIT 1); RETURN NEW;", (1,0,0))
        ], start=1):
            w.sql(f"""CREATE FUNCTION fault_transition() RETURNS trigger LANGUAGE plpgsql AS $$
                 BEGIN {source} END $$;
                 CREATE TRIGGER fault BEFORE {event} ON fw_sessions FOR EACH ROW EXECUTE FUNCTION fault_transition()""")
            before = self.attempts()
            try:
                with self.subTest(iteration=iteration, event=event):
                    self.assertEqual(self.post("LOGIN"), "503 0 0 1 12")
                    self.assertEqual(tuple(a-b for a,b in zip(self.attempts(),before)), expected)
                    self.assertEqual(self.state(), f"1|1|0|{3*iteration}")
            finally:
                w.sql("DROP TRIGGER fault ON fw_sessions; DROP FUNCTION fault_transition()")

    def test_expiry_after_provisional_insert(self):
        self.seed(False)
        # Sequence values survive rollback and record the database clock on both
        # sides of the barrier in the AFTER INSERT trigger.
        barrier = "pg_advisory_xact_lock(630917, 1)"
        w.sql(f"""CREATE SEQUENCE expiry_insert_ms; CREATE SEQUENCE expiry_release_ms;
            GRANT UPDATE ON SEQUENCE expiry_insert_ms, expiry_release_ms TO framework_account;
            CREATE FUNCTION wait_expiry() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                PERFORM setval('public.expiry_insert_ms', {w.CLOCK});
                PERFORM {barrier};
                PERFORM setval('public.expiry_release_ms', {w.CLOCK});
                RETURN NEW;
            END $$;
            CREATE TRIGGER wait_expiry AFTER INSERT ON fw_sessions
                FOR EACH ROW WHEN (NEW.account_id IS NOT NULL) EXECUTE FUNCTION wait_expiry()""")
        self.addCleanup(w.sql, "DROP TRIGGER wait_expiry ON fw_sessions; DROP FUNCTION wait_expiry(); "
                        "DROP SEQUENCE expiry_insert_ms, expiry_release_ms")
        # The dedicated worker's database timeout leaves room for the lock hold.
        # Arm the real predecessor deadline only after that worker is ready.
        with w.child([w.EXE, "--expiry-proof"], w.BASE_ENV) as worker:
            self.assertEqual(w.receive(worker), "READY")
            with w.holding(f"DO $$ BEGIN PERFORM {barrier}; END $$"):
                deadline = int(w.sql(f"UPDATE fw_sessions SET idle_end_ms=({w.CLOCK})+5000 RETURNING idle_end_ms"))
                ticket = self.start("LOGIN", worker)
                cutoff = time.monotonic() + 5
                while True:
                    inserted = self.sequence("expiry_insert_ms")
                    if inserted:
                        break
                    if time.monotonic() >= cutoff:
                        self.fail(f"provisional insert missing: state {self.state()}, attempts {self.attempts()}")
                    time.sleep(0.01)
                self.assertLess(inserted, deadline)
                self.assertEqual(self.sequence("expiry_release_ms"), 0)
                self.assertEqual(self.attempts(), (2,0,1))
                self.assertEqual(self.state(), "1|1|0|3")
                # Check the database wall clock while the successor is still
                # held so the final production sample follows actual expiry.
                w.sql(f"SELECT pg_sleep(GREATEST(0, ({deadline} - ({w.CLOCK}) + 1) / 1000.0))")
                self.assertGreaterEqual(int(w.sql(f"SELECT {w.CLOCK}")), deadline)
            self.assertEqual(w.finish(worker, ticket), "503 0 0 1 12")
        self.assertGreaterEqual(self.sequence("expiry_release_ms"), deadline)
        self.assertEqual(self.state(), "1|1|0|3")
        self.assertEqual(self.attempts(), (2,0,1))

    def test_logout_revocation_before_account_lock(self):
        self.seed(True)
        with w.holding("UPDATE fw_accounts SET generation=generation+1,active=false") as pid:
            ticket = self.start("LOGOUT")
            self.waiter(pid,"framework_account","fw_accounts","RowShareLock")
            print("logout waited for revocation account lock; retained " + self.state())
        self.assertEqual(w.finish(self.worker,ticket), "403 0 0 0 7")
        w.sql("UPDATE fw_accounts SET active=true")
        self.assertEqual(self.post("LOGOUT"), "403 0 0 0 7")
        self.assertEqual((self.state(), self.attempts()), ("1|1|1|0", (1,0,0)))

    def test_logout_holds_account_against_revocation(self):
        self.seed(True)
        with w.child([*w.PSQL, "-U", "framework_admin"], w.BASE_ENV) as admin:
            with w.holding("DO $$ BEGIN PERFORM id FROM fw_sessions FOR UPDATE; END $$") as pid:
                ticket = self.start("LOGOUT")
                service = self.waiter(pid,"framework_account","fw_sessions","RowShareLock")
                w.send(admin, "UPDATE fw_accounts SET generation=2; SELECT 'REVOKED';")
                self.waiter(service,"framework_admin","fw_accounts","RowExclusiveLock")
                self.assertEqual(self.state(), "1|1|1|0")
                print("logout held account, waited on session; revocation waited on account; retained 1/1")
            self.assertEqual(w.receive(admin),"REVOKED")
            self.assertEqual(w.finish(self.worker,ticket), "303 1 0 0 7")
        self.assertEqual(self.state(), "0|0|0|0")

    def test_checkout_scope_after_charge(self):
        self.seed(False)
        for signal, expected, scans in [("LIVE","403 0 0 1 8",1), ("SPEND","503 0 0 0 7",0)]:
            replica = self.replica()
            stat = "SELECT coalesce(idx_scan,0)+seq_scan FROM pg_stat_all_tables WHERE relid='fw_accounts'::regclass"
            before = int(w.sql(stat))
            with w.holding("UPDATE fw_login_gate SET floor_ms=floor_ms") as holder:
                ticket = self.start("LOGIN-CHECKOUT", replica, password="wrong")
                self.waiter(holder,"framework_account","fw_login_gate","RowShareLock")
                w.send(replica,"QUEUE")
                self.assertEqual(w.receive(replica),"QUEUED")
                released = time.monotonic()
            self.assertEqual(w.receive(replica),"HELD")
            w.send(replica,signal)
            self.assertEqual(w.finish(replica,ticket), expected)
            # The checkout starts after the release and times out after 1 s,
            # with the same answer as a refused reservation.
            if signal == "SPEND":
                self.assertLess(time.monotonic()-released, 1.0, "the checkout may have timed out")
            w.send(replica,"STOP")
            self.assertEqual(replica.wait(timeout=2),0)
            self.assertEqual(int(w.sql(stat))-before, scans)
            print(f"after admission checkout {signal}: account scans {scans}, result {expected}")
        self.assertEqual(self.state(),"1|1|0|6")

    def test_deferred_clock_floor(self):
        self.seed(False)
        ticket = self.start("LOGIN-WAIT")
        self.assertEqual(w.receive(self.worker),"VERIFY")
        w.sql("UPDATE fw_session_gate SET floor_ms=253402300799999")
        w.send(self.worker,"GO")
        self.assertEqual(w.finish(self.worker,ticket),"503 0 0 1 12")
        self.assertEqual((self.state(),self.attempts()),("1|1|0|3",(1,0,0)))

    def test_password_and_identity_replacement(self):
        self.seed(False)
        self.assertEqual(catalog.setup("replacement@example.test", secrets.token_hex(24).encode())[0],0)
        w.sql("CREATE TABLE original_accounts AS SELECT * FROM fw_accounts")
        self.addCleanup(w.sql, """UPDATE fw_accounts a SET email_key=o.email_key, verifier=o.verifier
            FROM original_accounts o WHERE a.id=o.id; DROP TABLE original_accounts;
            DELETE FROM fw_accounts WHERE email_key='replacement@example.test'""")
        for change in [
            "UPDATE fw_accounts SET verifier=(SELECT verifier FROM original_accounts WHERE email_key='replacement@example.test') "
            "WHERE email_key='fixture@example.test'",
            "UPDATE fw_accounts SET email_key='temporary@example.test' WHERE email_key='fixture@example.test'; "
            "UPDATE fw_accounts SET email_key='fixture@example.test' WHERE email_key='replacement@example.test'"
        ]:
            ticket = self.start("LOGIN-WAIT")
            self.assertEqual(w.receive(self.worker),"VERIFY")
            w.sql(change)
            w.send(self.worker,"GO")
            self.assertEqual(w.finish(self.worker,ticket),"403 0 0 1 12")
            w.sql("UPDATE fw_accounts a SET verifier=o.verifier FROM original_accounts o WHERE o.id=a.id")
        w.sql("UPDATE fw_accounts SET email_key='replacement@example.test' WHERE email_key='fixture@example.test'")
        self.assertEqual((self.state(),self.attempts()),("1|1|0|6",(1,0,0)))

    def test_precommit_interruption(self):
        self.seed(True)
        observed = str(Path(sys.argv[5]).resolve())
        with w.child([observed],w.BASE_ENV) as worker:
            self.assertEqual(w.receive(worker),"READY")
            w.sql("""CREATE FUNCTION interrupt_clear() RETURNS trigger LANGUAGE plpgsql AS $$
                BEGIN PERFORM pg_advisory_xact_lock(61204); RETURN NULL; END $$;
                CREATE CONSTRAINT TRIGGER interrupt AFTER DELETE ON fw_sessions DEFERRABLE INITIALLY DEFERRED
                FOR EACH ROW EXECUTE FUNCTION interrupt_clear()""")
            try:
                with w.holding("DO $$ BEGIN PERFORM pg_advisory_xact_lock(61204); END $$") as holder:
                    ticket = self.start("LOGOUT",worker)
                    pid = self.waiter(holder,"framework_account")
                    self.assertEqual(w.sql(f"SELECT upper(trim(query))='COMMIT' FROM pg_stat_activity WHERE pid={pid}"),"t")
                    self.assertEqual((self.state(),self.attempts()),("1|1|1|0",(1,1,0)))
                    self.assertEqual(w.sql(f"SELECT pg_terminate_backend({pid})"),"t")
                    self.assertEqual(w.finish(worker,ticket),"503 0 0 0 7")
                    self.assertEqual(w.call(worker,"UNKNOWN-COUNT"),"1")
                    print("interrupted real COMMIT; actual unknown 1, delete attempts 1, retained " + self.state())
                self.assertEqual(self.state(),"1|1|1|0")
            finally:
                w.sql("DROP TRIGGER interrupt ON fw_sessions; DROP FUNCTION interrupt_clear()")

    def test_discard_confirmed_issue(self):
        self.seed(False)
        observed = str(Path(sys.argv[5]).resolve())
        with w.child([observed],w.BASE_ENV) as worker:
            self.assertEqual(w.receive(worker),"READY")
            self.assertEqual(self.post("LOGIN-DISCARD",worker=worker),"503 1 0 1 12")
            self.assertEqual(w.call(worker,"UNKNOWN-COUNT"),"0")
        self.assertEqual((self.state(),self.attempts()),("1|1|1|3",(2,1,0)))

    def test_wait_past_locked_deadline(self):
        with w.child([str(Path(sys.argv[5]).resolve())], w.BASE_ENV) as observed:
            self.assertEqual(w.receive(observed),"READY")
            self.assertEqual(w.call(observed,"DEADLINES"),"CHECKED")
        self.seed(True)
        for column in ["idle_end_ms","absolute_end_ms"]:
            deadline = int(w.sql("SELECT " + w.CLOCK)) + 500
            w.sql(f"UPDATE fw_sessions SET idle_end_ms={deadline},"
                  f"absolute_end_ms={deadline if column == 'absolute_end_ms' else deadline+1000}")
            with w.holding("DO $$ BEGIN PERFORM id FROM fw_sessions FOR UPDATE; END $$") as holder:
                ticket = self.start("LOGOUT")
                self.waiter(holder,"framework_account","fw_sessions","RowShareLock")
                self.assertEqual(w.sql(f"SELECT {w.CLOCK}<{deadline}"),"t")
                while w.sql(f"SELECT {w.CLOCK}>={deadline}") != "t":
                    time.sleep(0.005)
            self.assertEqual(w.finish(self.worker,ticket),"403 0 0 0 7")
        self.assertEqual(self.attempts(),(1,0,2))
        self.assertEqual(self.state(),"1|1|1|0")

    def test_stale_touch_after_logout(self):
        self.seed(True)
        other = self.replica()
        with w.holding("UPDATE fw_session_gate SET physical=physical") as holder:
            logout = self.start("LOGOUT")
            first = self.waiter(holder,"framework_account","fw_session_gate","RowShareLock")
            home = w.issue(other,"HOME")
            cutoff = time.monotonic() + 0.85
            while time.monotonic() < cutoff:
                waiting = w.sql("""SELECT pid FROM pg_stat_activity a WHERE usename='framework_account'
                    AND cardinality(pg_blocking_pids(pid))>0 AND EXISTS (SELECT FROM pg_locks l
                    WHERE l.pid=a.pid AND l.relation='fw_session_gate'::regclass AND l.granted
                    AND l.mode='RowShareLock')""").splitlines()
                if len(waiting)==2 and str(first) in waiting:
                    break
                time.sleep(0.005)
            else:
                self.fail("both workers must hold pre-delete snapshots and wait on the same gate")
        self.assertEqual(w.finish(self.worker,logout),"303 1 0 0 7")
        self.assertEqual(w.finish(other,home),"403")
        self.assertEqual((self.attempts(),self.state()),((1,1,0),"0|0|0|0"))

    def test_login_quota_before_password(self):
        self.seed(False)
        self.assertEqual(self.post("LOGIN","wrong"),"403 0 0 1 8")
        w.sql("UPDATE fw_login_buckets SET attempts=5 WHERE key LIKE 'q1/i%'")
        self.assertEqual(self.post("LOGIN"),"429 0 0 0 7")
        self.assertEqual(self.state(),"1|1|0|7")
        self.assertEqual(self.attempts(),(1,0,0))

    def test_persisted_digest_evidence(self):
        self.seed(False)
        predecessor = stored_session(False)
        self.assertEqual(self.post("LOGIN"), "303 1 2 1 12")
        held = stored_session(True)
        current = stored_session(True)
        self.assertTrue(confirms_rotation(predecessor, held, current))
        for field in ("session_digest", "csrf_digest"):
            original = getattr(current, field)
            distinct = ("A" if original[0] != "A" else "B") + original[1:]
            for case, value in [("changed", distinct), ("stale", getattr(predecessor, field)),
                                ("noncanonical", original[:-1] + "B")]:
                with self.subTest(field=field, case=case):
                    altered = replace(current, **{field: value})
                    if case != "changed":
                        self.assertFalse(confirms_rotation(predecessor, altered, altered))
                    self.assertFalse(confirms_rotation(predecessor, held, altered))

    def test_current_state_recovery(self):
        import os
        import test_account_wire as wire

        def projection(identifier):
            # Independent maintenance observation after the request has drained.
            return w.sql(f"""BEGIN;
              LOCK TABLE fw_sessions, fw_session_gate IN SHARE MODE;
              SELECT physical,(SELECT count(*) FROM fw_sessions),
                CASE WHEN EXISTS (SELECT FROM fw_sessions WHERE id={identifier})
                  THEN 'retained' ELSE 'absent' END
              FROM fw_session_gate;
              COMMIT""")

        self.seed(True)
        logout_id = int(w.sql("SELECT id FROM fw_sessions"))
        self.assertEqual(projection(logout_id), "1|1|retained")
        self.assertEqual(self.call("HOME"), "200")
        self.assertEqual(self.post("LOGOUT"), "303 1 0 0 7")
        logout_state = projection(logout_id)
        self.assertEqual(self.call("HOME"), "403")

        self.seed(True)
        expiry_id = int(w.sql("SELECT id FROM fw_sessions"))
        self.assertGreater(expiry_id, logout_id)
        w.sql("UPDATE fw_sessions SET opened_ms=0,observed_ms=1,idle_end_ms=2,absolute_end_ms=3")
        self.assertEqual(projection(expiry_id), "1|1|retained")
        self.assertEqual(self.call("HOME"), "403")
        # Fail just the independent, subsequent anonymous allocation at COMMIT.
        # Its rollback leaves the earlier authorized cleanup as the sole deletion.
        w.sql("""CREATE FUNCTION fail_recovery_issue() RETURNS trigger LANGUAGE plpgsql AS $$
          BEGIN RAISE EXCEPTION 'fixture'; END $$;
          CREATE CONSTRAINT TRIGGER fail_recovery_issue AFTER INSERT ON fw_sessions
          DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION fail_recovery_issue()""")
        try:
            before = self.attempts()
            self.assertEqual(self.call("ISSUE-FAULT"), "503 0 0")
            self.assertEqual(tuple(a - b for a, b in zip(self.attempts(), before)), (1, 1, 0))
            self.assertEqual(projection(expiry_id), logout_state)
            self.assertEqual(logout_state, "0|0|absent")
            self.assertEqual(self.call("HOME"), "403")
        finally:
            w.sql("DROP TRIGGER fail_recovery_issue ON fw_sessions; DROP FUNCTION fail_recovery_issue()")

        exe = str(Path(sys.argv[2]).resolve())
        env = wire.environment("test", FRAMEWORK_ACCOUNTS_DATABASE_URL=os.environ["FRAMEWORK_TEST_ACCOUNT_URI"])
        with wire.server("--accounts", "--port=0", env=env, exe=exe) as port:
            pair = wire.pair_redirect(wire.request(port, "GET", "/login"), "/login")
            form = wire.Form(wire.clean(wire.request(port, "GET", "/login", pair=pair), 200))
            self.assertTrue(dict(form.fields)["_token"] == pair["csrf"])
            fresh = wire.pair_redirect(wire.request(port, "POST", "/login", pair=pair,
                form={"email": "fixture@example.test", "password": self.secret, "_token": pair["csrf"]}), "/account")
            wire.stored(fresh, True)
            self.assertEqual(wire.clean(wire.request(port, "GET", "/account", pair=fresh), 200)[:15],
                             b"<!doctype html>")
        print("current-state maintenance: logout and expiry cleanup independently converge to physical=0 retained=0 "
              "identified=absent; expired retained session denied; fresh user login succeeded")

    def test_lost_commit_confirmation(self):
        from account_commit_gate import owned_gate, verify_sources
        verify_sources()
        for observed, exe in [(False,w.EXE),(True,str(Path(sys.argv[5]).resolve()))]:
            for logout in [False,True]:
                with self.subTest(observed=observed, logout=logout):
                    w.sql("TRUNCATE fw_sessions,fw_login_buckets; UPDATE fw_session_gate SET physical=0,floor_ms=0; "
                          "UPDATE fw_login_gate SET physical=0,floor_ms=0")
                    self.seed(logout)
                    predecessor = stored_session(logout)
                    self.assertIsNotNone(predecessor)
                    before = self.attempts()
                    with owned_gate() as gate, w.child([exe], dict(w.BASE_ENV, FRAMEWORK_TEST_ACK_GATE="owned")) as process:
                        self.assertEqual(w.receive(process), "READY")
                        if logout:
                            gate.armed.set()
                            ticket = self.start("LOGOUT", process)
                        else:
                            ticket = self.start("LOGIN-WAIT", process)
                            self.assertEqual(w.receive(process), "VERIFY")
                            self.assertEqual(self.state(), "1|1|0|3")
                            gate.armed.set()
                            w.send(process, "GO")
                        self.assertTrue(gate.confirmed.wait(timeout=3), "missing selected real COMMIT + idle ReadyForQuery")
                        def persisted():
                            return (self.state(), w.sql(f"SELECT count(*) FROM fw_sessions WHERE id={predecessor.id}"),
                                    stored_session(True))
                        at_commit = persisted()
                        self.assertEqual(at_commit[:2], ("0|0|0|0" if logout else "1|1|1|3","0"))
                        if logout:
                            self.assertIsNone(at_commit[2])
                        else:
                            self.assertTrue(confirms_rotation(predecessor, at_commit[2], at_commit[2]))
                        gate.release.set()
                        expected = "503 0 0 0 7" if logout else "503 0 0 1 12"
                        self.assertEqual(w.finish(process,ticket), expected)
                        classification = w.call(process, "UNKNOWN-COUNT")
                        self.assertEqual(classification, "1" if observed else "UNOBSERVED")
                        self.assertEqual(gate.selected, 1)
                        after_close = persisted()
                        self.assertEqual(after_close[:2], at_commit[:2])
                        if logout:
                            self.assertIsNone(after_close[2])
                        else:
                            self.assertTrue(confirms_rotation(predecessor, at_commit[2], after_close[2]))
                        self.assertEqual(tuple(a-b for a,b in zip(self.attempts(),before)),
                                         (0,1,0) if logout else (1,1,0))
                        self.assertEqual(gate.errors, [])
                        print(f"held committed {'clear' if logout else 'rotation'}; classifications {classification}; "
                              f"attempts 1, state {at_commit[0]}, old rows {at_commit[1]}, response {expected}")


if __name__ == "__main__":
    suite = AccountTransactions if sys.argv[4:5] == ["transactions"] else AccountSessions
    unittest.main(argv=[sys.argv[0], suite.__name__], verbosity=2)
