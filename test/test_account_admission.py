"""Observe the installed owner's transactions from separate private-cluster connections."""
from contextlib import ExitStack
from pathlib import Path
import sys
import time
import unittest

import test_account_catalog as catalog
import test_storage_processes as workers

WIDTH = 60000
PEER = "q1/p8:0080ff01"
EMAIL = "q1/i21:first+tag@example.com"
LOGIN = "LOGIN 1 4001 First+Tag@Example.COM"


def snapshot(policy):
    return workers.sql(f"""SELECT physical, floor_ms, (SELECT count(*) FROM fw_{policy}_buckets),
      (SELECT coalesce(sum(attempts),0) FROM fw_{policy}_buckets) FROM fw_{policy}_gate""")


def reset(policy):
    workers.sql(f"TRUNCATE fw_{policy}_buckets; UPDATE fw_{policy}_gate SET physical=0,floor_ms=0")


def fresh_window():
    # Keep the bounded assertion sequence away from the next real DB boundary.
    now = int(workers.sql("SELECT " + workers.CLOCK))
    remaining = WIDTH - now % WIDTH
    if remaining < 10000:
        time.sleep(remaining / 1000 + 0.02)


class ProductionAdmission(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        catalog.require_owned_environment()
        catalog.cli("migrate", executable=Path(sys.argv[2]).resolve())
        catalog.install_accounts()

    def setUp(self):
        reset("form")
        reset("login")
        fresh_window()
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.workers = []
        for _ in range(2):
            worker = stack.enter_context(workers.child([workers.EXE], workers.BASE_ENV))
            self.assertEqual(workers.receive(worker), "READY")
            self.workers.append(worker)

    def call(self, command):
        return workers.call(self.workers[0], command)

    def counts(self, policy, physical, attempts):
        actual, floor, rows, charged = map(int, snapshot(policy).split("|"))
        self.assertEqual((actual, rows, charged), (physical, physical, attempts))
        self.assertGreater(floor, 0)

    def race(self, policy, commands):
        with workers.holding(f"UPDATE fw_{policy}_gate SET floor_ms=floor_ms") as holder:
            tickets = [workers.issue(w, c) for w, c in zip(self.workers, commands)]
            deadline = time.monotonic() + 0.85
            while time.monotonic() < deadline:
                observed = workers.sql(f"""SELECT count(*), count(*) FILTER (WHERE {holder}=ANY(pg_blocking_pids(pid))) FROM pg_stat_activity
                  WHERE datname=current_database() AND usename='framework_account'
                  AND wait_event_type='Lock' AND cardinality(pg_blocking_pids(pid))>0
                  AND EXISTS (SELECT FROM pg_locks l WHERE l.pid=pg_stat_activity.pid
                    AND l.relation='fw_{policy}_gate'::regclass AND l.mode='RowShareLock' AND l.granted)""")
                # PostgreSQL may queue the second waiter behind the first.
                if observed in ("2|1", "2|2"):
                    break
                time.sleep(0.01)
            else:
                self.fail(f"expected two blocked account transactions at the held gate, observed {observed}")
        results = [workers.finish(w, t) for w, t in zip(self.workers, tickets)]
        self.assertEqual(results.count("ADMIT"), 1)
        self.assertTrue(any(r.startswith("DENY ") and 1 <= int(r[5:]) <= 60 for r in results))
        print(f"{policy}: two independent workers observed waiting; one admitted, one denied", flush=True)
        return results.index("ADMIT")

    def test_canonical_ports_and_policy_isolation(self):
        for command in [LOGIN] + ["LOGIN 1 6000 FIRST+TAG@EXAMPLE.COM"] * 4:
            self.assertEqual(self.call(command), "ADMIT")
        self.assertTrue(self.call("LOGIN 2 4002 first+tag@example.com").startswith("DENY "))
        self.counts("login", 3, 15)
        self.assertEqual(workers.sql("SELECT key FROM fw_login_buckets ORDER BY key").splitlines(),
                         ["q1/g0:", EMAIL, PEER])
        self.assertEqual(self.call("LOGIN 1 6000 second@example.com"), "ADMIT")
        self.assertEqual(self.call("FORM 1 7000"), "ADMIT")
        self.counts("form", 2, 2)
        self.counts("login", 4, 18)

    def test_outer_charge_and_timeout(self):
        self.assertEqual(self.call("NESTED"), "ERROR NESTED")
        self.assertEqual(snapshot("form"), "0|0|0|0")
        with workers.holding("UPDATE fw_form_gate SET floor_ms=floor_ms"):
            self.assertEqual(self.call("FORM 1 80"), "ERROR TIMEOUT")
        self.assertEqual(snapshot("form"), "0|0|0|0")
        self.assertEqual(self.call("FORM 1 80"), "ADMIT")
        prior = snapshot("form")
        self.assertEqual(self.call("ROLLBACK"), "ROLLED BACK")
        self.assertEqual(snapshot("form"), prior)
        self.counts("form", 2, 2)

    def test_fixed_limits(self):
        for policy, request, key, limit in [
            ("form", "FORM 1 9000", "q1/g0:", 120),
            ("form", "FORM 1 9000", PEER, 20),
            ("login", LOGIN, PEER, 12),
        ]:
            with self.subTest(policy=policy, key=key):
                reset(policy)
                self.assertEqual(self.call(request), "ADMIT")
                workers.sql(f"UPDATE fw_{policy}_buckets SET attempts={limit-1} WHERE key='{key}'")
                self.assertEqual(self.call(request), "ADMIT")
                prior = snapshot(policy).split("|")
                denial = self.call(request)
                self.assertTrue(denial.startswith("DENY ") and 1 <= int(denial[5:]) <= 60)
                after = snapshot(policy).split("|")
                self.assertEqual((after[0], *after[2:]), (prior[0], *prior[2:]))
                self.assertEqual(workers.sql(f"SELECT attempts FROM fw_{policy}_buckets WHERE key='{key}'"),
                                 str(limit))

    def test_canonical_stored_keys_survive_validation(self):
        self.assertEqual(self.call(LOGIN), "ADMIT")
        workers.sql("UPDATE fw_login_buckets SET expires=60000")
        self.assertEqual(self.call(LOGIN), "ADMIT")
        self.counts("login", 3, 3)

    def test_identifier_bounds(self):
        maximum = "a" * 64 + "@" + "b" * 62 + "." + "c" * 61 + ".dd"
        oversized = maximum + "d"
        for address, total, last_label in [(maximum, 192, 2), (oversized, 193, 3)]:
            raw = address.encode("ascii")
            local, domain = raw.split(b"@")
            labels = domain.split(b".")
            self.assertEqual(len(raw), total)
            self.assertEqual(len(local), 64)
            self.assertEqual([len(label) for label in labels], [62, 61, last_label])
            self.assertTrue(all(part.isalpha() for part in [local, *labels]))

        before = snapshot("login")
        self.assertEqual(before, "0|0|0|0")
        self.assertEqual(self.call("LOGIN 1 80 " + oversized), "INVALID EMAIL")
        self.assertEqual(snapshot("login"), before)
        self.assertEqual(self.call("LOGIN 1 80 " + maximum), "ADMIT")
        self.counts("login", 3, 3)
        frame = workers.sql("SELECT octet_length(key), key FROM fw_login_buckets WHERE key LIKE 'q1/i%'")
        self.assertEqual(frame, "200|q1/i192:" + maximum)
        print("193 bytes: INVALID EMAIL, zero floor, physical count, rows and attempts; "
              "192 bytes: ADMIT, 3 rows and charges, exact 200-byte identifier frame", flush=True)

    def test_last_credit(self):
        self.assertEqual(self.call(LOGIN), "ADMIT")
        workers.sql("UPDATE fw_login_buckets SET attempts=59 WHERE key='q1/g0:'")
        winner = self.race("login", [LOGIN, "LOGIN 2 9000 other@test.example"])
        # Both processes request three dimensions. The losing request contributes none.
        self.counts("login", 3 if winner == 0 else 5, 64)
        expected = {"q1/g0:": 60, PEER: 2 if winner == 0 else 1, EMAIL: 2 if winner == 0 else 1}
        if winner == 1:
            expected.update({"q1/p8:0080ff02": 1, "q1/i18:other@test.example": 1})
        rows = workers.sql("SELECT key,attempts FROM fw_login_buckets").splitlines()
        self.assertEqual(dict(row.split("|") for row in rows), {k: str(v) for k, v in expected.items()})
        print(f"login global=60, total charges=64, retained rows={len(rows)}", flush=True)

    def test_last_row(self):
        self.assertEqual(self.call("FORM 1 4001"), "ADMIT")
        workers.sql("""INSERT INTO fw_form_buckets SELECT 'q1/p8:'||lpad(to_hex(n),8,'0'),1,
                    (SELECT expires FROM fw_form_buckets WHERE key='q1/g0:') FROM generate_series(1,253) n;
                    UPDATE fw_form_gate SET physical=255""")
        winner = self.race("form", ["FORM 2 91", "FORM 3 92"])
        self.counts("form", 256, 257)
        self.assertEqual(workers.sql("SELECT count(*) FROM fw_form_buckets WHERE key IN "
                                     "('q1/p8:0080ff02','q1/p8:0080ff03')"), "1")
        self.assertEqual(workers.sql(f"SELECT attempts FROM fw_form_buckets WHERE key='q1/p8:0080ff0{winner+2}'"), "1")
        print("form physical=actual=256, total charges=257", flush=True)

    def test_sweep_budget(self):
        workers.sql("""INSERT INTO fw_form_buckets SELECT 'q1/p8:'||lpad(to_hex(n),8,'0'),1,60000
                    FROM generate_series(1,11) n; UPDATE fw_form_gate SET physical=11""")
        self.assertEqual(self.call("FORM 1 91"), "ADMIT")
        self.counts("form", 5, 5)
        self.assertEqual(workers.sql("SELECT count(*) FROM fw_form_buckets WHERE expires=60000"), "3")

    def test_scope_grammar_rolls_back_cleanup(self):
        for policy, key, request in [
            ("login", "q1/i21:First+Tag@example.com", LOGIN),
            ("login", "q1/i20:first+tag@example.com", LOGIN),
            ("login", "q1/i4:test", LOGIN),
            ("login", "q1/p8:0080FF01", LOGIN),
            ("login", "q1/p2:01", LOGIN),
            ("form", EMAIL, "FORM 1 91"),
        ]:
            with self.subTest(policy=policy, key=key):
                reset(policy)
                workers.sql(f"""INSERT INTO fw_{policy}_buckets VALUES ('q1/g0:',1,60000),
                           ('{key}',1,60000); UPDATE fw_{policy}_gate SET physical=2""")
                self.assertEqual(self.call(request), "ERROR DATA")
                self.assertEqual(snapshot(policy), "2|0|2|2")

    def test_drift_and_clock(self):
        for policy, request in [("login", LOGIN), ("form", "FORM 1 91")]:
            with self.subTest(policy=policy):
                workers.sql(f"UPDATE fw_{policy}_gate SET generation=2")
                try:
                    self.assertEqual(self.call("REOPEN"), "ERROR CONFIG")
                    self.assertEqual(self.call(request), "ERROR CONFIG")
                    self.assertEqual(snapshot(policy), "0|0|0|0")
                finally:
                    workers.sql(f"UPDATE fw_{policy}_gate SET generation=1")
                workers.sql(f"UPDATE fw_{policy}_gate SET floor_ms=253402300799999")
                self.assertEqual(self.call(request), "ERROR DATA")
                self.assertEqual(snapshot(policy), "0|253402300799999|0|0")


if __name__ == "__main__":
    unittest.main(argv=[sys.argv[0]], verbosity=2)
