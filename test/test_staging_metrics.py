"""Exercise the offline comparison only. These numbers are test fixtures."""
from collections import Counter
import hashlib
import io
import json
from pathlib import Path
import re
import runpy
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/staging_metrics.py"
metrics = runpy.run_path(str(SCRIPT))


def encode(value):
    return json.dumps(value).encode() + b"\n"


class Metrics(unittest.TestCase):
    def setUp(self):
        self.reset_samples()

    def reset_samples(self):
        self.identity = dict(schema_version=1, revision="a"*40, artifact_sha256="b"*64,
                             workload_sha256="c"*64)
        limits = dict(windows=2, min_offered=50, min_successes=45, min_refusals=0,
                      error_ppm=10000, p95_ms=2, p99_ms=20, cpu_millicores=900, rss_mib=256,
                      pool_used=4, waiting=3, oldest_waiting_ms=80, expired_leases=0, failed=0)
        self.drill = dict(shutdown_ms=300, alert_ms=600, recovery_ms=5000, data_loss_ms=0)
        self.plan = dict(self.identity, window_ms=1000, soak=limits,
                         overload=dict(limits, windows=1, min_refusals=1), drill=self.drill)
        self.header = dict(self.identity, plan_sha256=hashlib.sha256(encode(self.plan)).hexdigest())
        sample = dict(phase="soak", start_ms=0, end_ms=1000, offered=50, errors=1, refusals=0,
                      latency_ms=[[2, 49]], cpu_millicores=900, rss_mib=256, pool_used=4,
                      queue=dict(waiting=3, leased=1, oldest_waiting_ms=80, expired_leases=0, failed=0))
        self.rows = [sample, dict(sample, start_ms=1000, end_ms=2000, errors=0, latency_ms=[[2, 46], [20, 4]]),
                     dict(sample, phase="overload", start_ms=0, end_ms=1000, errors=0, refusals=5,
                          latency_ms=[[1, 45]]), dict(drill=dict(self.drill))]
        for row in self.rows[:-1]:
            row["queue"] = dict(row["queue"])

    def evaluate(self):
        data = encode(self.header) + b"".join(map(encode, self.rows))
        return metrics["evaluate"](encode(self.plan), io.BytesIO(data), self.header["plan_sha256"])

    def test_nearest_ranks_over_successes_and_separate_refusals(self):
        result = self.evaluate()
        self.assertTrue(result["within_budgets"])
        soak = result["soak"]
        self.assertEqual((soak["p95_ms"], soak["p99_ms"], soak["error_ppm"]), (2, 20, 10000))
        self.assertEqual((soak["successes"], soak["offered"], soak["errors"]), (99, 100, 1))
        self.assertEqual(result["overload"]["refusals"], 5)
        self.assertEqual(result["overload"]["error_ppm"], 0)
        self.assertEqual(soak["duration_ms"], 2000)

    def test_documented_inputs(self):
        guide = (SCRIPT.parents[2] / "docs/verification/staging-metrics.md").read_text()
        plan, samples = re.findall(r"```jsonl?\n(.*?)```", guide, re.S)
        digest = hashlib.sha256(plan.encode()).hexdigest()
        stream = io.BytesIO(samples.replace("PLAN_SHA256", digest).encode())
        result = metrics["evaluate"](plan.encode(), stream, digest)
        self.assertTrue(result["within_budgets"])
        self.assertEqual(result["overload"]["p99_ms"], 90)

    def test_percentiles_match_individually_sorted_samples(self):
        for size in (1, 2, 19, 20, 21, 99, 100, 101, 1111):
            individual = [(i * 73) % 193 for i in range(size)]
            for row, samples in zip(self.rows[:2], (individual[::2], individual[1::2])):
                row.update(errors=0, offered=len(samples), latency_ms=sorted(Counter(samples).items()))
            soak = self.evaluate()["soak"]
            for rank in (95, 99):
                index = (size * rank + 99) // 100 - 1
                self.assertEqual(soak[f"p{rank}_ms"], sorted(individual)[index])

    def test_invalid_targets_cannot_be_registered(self):
        for change in (dict(error_ppm=1_000_001), dict(windows=0), dict(min_refusals=1),
                       dict(p99_ms=1), dict(cpu_millicores=-1), dict(pool_used=0.5)):
            self.reset_samples()
            self.plan["soak"].update(change)
            with self.subTest(change=change), self.assertRaises(ValueError):
                metrics["plan_for"](encode(self.plan))

    def test_identity_or_plan_drift(self):
        for field in (*self.identity, "plan_sha256"):
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.reset_samples()
                self.header[field] = "d"*64
                self.evaluate()
        self.reset_samples()
        self.plan["soak"]["p95_ms"] += 1
        with self.assertRaises(ValueError):
            self.evaluate()

    def test_omissions_ambiguity_and_malformed_counts(self):
        for change in (dict(start_ms=1), dict(end_ms=0), dict(phase="overload"), dict(errors=True),
                       dict(offered=51), dict(refusals=-1), dict(latency_ms=[[1, 48], [1, 1]]),
                       dict(latency_ms=[[1, 0], [2, 49]]), dict(queue={}), dict(secret="never echo")):
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.reset_samples()
                self.rows[0].update(change)
                self.evaluate()
        for position in range(4):
            self.reset_samples()
            del self.rows[position]
            with self.assertRaises(ValueError):
                self.evaluate()
        self.reset_samples()
        self.rows.append(self.rows[-1])
        with self.assertRaises(ValueError):
            self.evaluate()
        with self.assertRaises(ValueError):
            metrics["parse"](b'{"errors": 0, "errors": 1}')

    def test_violations_are_identified_without_rounding_down(self):
        self.rows[0].update(cpu_millicores=901, rss_mib=257, pool_used=5, errors=2, latency_ms=[[35, 48]])
        self.rows[0]["queue"].update(waiting=4, oldest_waiting_ms=81, expired_leases=1, failed=1)
        self.rows[2].update(refusals=0, latency_ms=[[1, 50]])
        self.rows[-1]["drill"] = {key: value+1 for key, value in self.drill.items()}
        result = self.evaluate()
        self.assertFalse(result["within_budgets"])
        expected = {"soak." + k for k in ("cpu_millicores", "rss_mib", "pool_used", "error_ppm",
                    "p95_ms", "p99_ms", "waiting", "oldest_waiting_ms", "expired_leases", "failed")}
        expected.update("drill." + k for k in self.drill)
        self.assertEqual(set(result["violations"]), expected | {"overload.min_refusals"})

    def test_empty_traffic_and_no_due_job(self):
        self.rows[0].update(offered=0, errors=0, latency_ms=[])
        self.rows[1].update(offered=50, errors=50, latency_ms=[])
        self.rows[2]["queue"].update(waiting=0, oldest_waiting_ms=None)
        result = self.evaluate()
        self.assertFalse(result["within_budgets"])
        self.assertIn("soak.min_offered", result["violations"])
        self.assertIn("soak.min_successes", result["violations"])
        self.assertIsNone(result["soak"]["p99_ms"])
        self.assertEqual(result["overload"]["oldest_waiting_ms"], 0)
        self.rows[1].update(offered=0, errors=0)
        self.assertIsNone(self.evaluate()["soak"]["error_ppm"])

    def test_single_error_above_a_zero_budget_is_visible(self):
        self.plan["soak"]["error_ppm"] = 0
        self.header["plan_sha256"] = hashlib.sha256(encode(self.plan)).hexdigest()
        self.rows[0].update(offered=2_000_001, latency_ms=[[1, 2_000_000]])
        report = self.evaluate()
        self.assertEqual(report["soak"]["error_ppm"], 1)
        self.assertIn("soak.error_ppm", report["violations"])

    def test_cli_distinguishes_breaches_from_invalid_or_sensitive_input(self):
        with tempfile.TemporaryDirectory() as tmp:
            plan, samples = Path(tmp, "plan.json"), Path(tmp, "samples.jsonl")
            plan.write_bytes(encode(self.plan))
            command = [sys.executable, "-IB", str(SCRIPT), str(plan)]
            digest = subprocess.check_output(command, timeout=10).decode().strip()
            self.assertEqual(digest, self.header["plan_sha256"])
            command.extend(["--samples", str(samples), "--plan-sha256", digest])
            for code in (0, 1, 2):
                if code == 1:
                    self.rows[-1]["drill"]["data_loss_ms"] += 1
                if code == 2:
                    self.rows[0]["extra"] = "PRIVATE-MARKER"
                samples.write_bytes(encode(self.header) + b"".join(map(encode, self.rows)))
                result = subprocess.run(command, capture_output=True, timeout=10)
                self.assertEqual(result.returncode, code)
                self.assertNotIn(b"PRIVATE-MARKER", result.stdout + result.stderr)
                if code == 2:
                    self.assertFalse(result.stdout)
                else:
                    output = json.loads(result.stdout)
                    self.assertEqual(output["within_budgets"], code == 0)
                    self.assertEqual(output["samples_sha256"], hashlib.sha256(samples.read_bytes()).hexdigest())


if __name__ == "__main__":
    unittest.main()
