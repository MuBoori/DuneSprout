"""Exercise the scorecard and verify the reported pilot counts."""
import json
import unittest

import compare


def trial(framework, number=1):
    return dict(framework=framework, revision="fixture", trial=number,
                brief_sha256=compare.BRIEF, model="fixture", effort="medium",
                tool_calls=8, elapsed_ms=1234, input_tokens=80, cached_input_tokens=60,
                output_tokens=20, checks=dict.fromkeys(compare.CHECKS, "pass"))


def group():
    return [trial(name) for name in compare.FRAMEWORKS]


class Comparisons(unittest.TestCase):
    def test_pilot_table(self):
        rows = json.loads((compare.HERE / "pilot.json").read_text(),
                          object_pairs_hook=compare.unique_keys)
        report = compare.report(rows)
        self.assertEqual(report["rounds"], 1)
        doc = (compare.HERE.parent.parent / "docs/benchmarks.md").read_text()
        names = {"dunesprout": "DuneSprout", "laravel-go": "Laravel Go", "laravel-rust": "Laravel Rust"}
        for row in report["runs"]:
            values = [names[row["framework"]], f'{row["passed"]}/{len(compare.CHECKS)}']
            values.extend(f"{row[key]:,}" for key in (
                "defects", "tool_calls", "cached_input_tokens", "uncached_input_tokens",
                "output_tokens", "total_tokens"))
            values.append(f'{row["elapsed_ms"] / 1000:.3f}')
            self.assertIn("| " + " | ".join(values) + " |", doc.splitlines())

    def test_distinct_failures_missing_evidence_and_cache(self):
        rows = group()
        rows[0]["checks"].update(foreign_close="fail:ownership", private_receipt="fail:ownership",
                                 login="fail:session", worker="unverified")
        result = compare.report(rows)
        first = result["runs"][0]
        self.assertEqual((first["passed"], first["failed"], first["unverified"], first["defects"]),
                         (36, 3, 1, 2))
        self.assertEqual(first["total_tokens"], 100)
        self.assertEqual(first["uncached_input_tokens"], 20)
        self.assertEqual(result["rounds"], 1)

    def test_missing_duplicate_or_unbalanced_trials(self):
        for rows in [[], group()[:-1], group() + group(), group() + [trial(compare.FRAMEWORKS[0], 2)]]:
            with self.assertRaises(ValueError):
                compare.report(rows)

    def test_reject_inconsistent_or_incomplete_records(self):
        for change in [dict(model="other"), dict(effort="high"), dict(brief_sha256="wrong"),
                       dict(elapsed_ms=0), dict(output_tokens=True), dict(cached_input_tokens=81),
                       dict(checks={}), dict(trial=-1), dict(framework="other"), dict(revision="")]:
            rows = group()
            rows[-1].update(change)
            with self.assertRaises(ValueError):
                compare.report(rows)
        for result in ["", "fail", "fail:", "skipped", True]:
            rows = group()
            rows[-1]["checks"]["login"] = result
            with self.assertRaises(ValueError):
                compare.report(rows)

    def test_median_and_revision_stability(self):
        rows = group() + [trial(name, 2) for name in compare.FRAMEWORKS]
        rows[-1]["input_tokens"] = 100
        self.assertEqual(compare.report(rows)["medians"][rows[-1]["framework"]]["total_tokens"], 110)
        rows[-1]["revision"] = "silent-upgrade"
        with self.assertRaises(ValueError):
            compare.report(rows)


if __name__ == "__main__":
    unittest.main()
