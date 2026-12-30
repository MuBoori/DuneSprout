"""Reject changes that could silently distort the maintenance scorecard."""
import json
import unittest

from maintenance import HERE, validate


class MaintenanceTest(unittest.TestCase):
    def setUp(self):
        self.data = json.loads((HERE / "maintenance.json").read_text())
        self.rows = self.data["trials"]
        self.dune = {r["step"]: r for r in self.rows if r["arm"] == "dune"}

    def reject(self, reason):
        with self.assertRaisesRegex(ValueError, reason):
            validate(self.data)

    def test_duplicate_replaces_another_arm(self):
        self.rows[1] = self.rows[0]
        self.reject("one submission")

    def test_unmatched_brief(self):
        self.data["briefs"]["3"] += "Changed."
        self.reject("inconsistent maintenance brief")

    def test_source_chain(self):
        self.dune[2]["starting_source"] = self.dune[1]["starting_source"]
        self.reject("source chain broken")

    def test_double_count_cached_input(self):
        self.dune[1]["total_tokens"] += self.dune[1]["cached_input_tokens"]
        self.reject("token mismatch")

    def test_failure_mislabeled_as_inherited(self):
        row = self.dune[3]
        row["escaped"] = 0
        row["findings"]["inherited"] = row["findings"].pop("escaped")
        self.reject("unexplained new failure")

    def test_repeated_failure_counted_twice(self):
        row = self.dune[4]
        row["escaped"] = 1
        row["findings"]["escaped"] = [row["findings"].pop("inherited")]
        self.reject("unexplained new failure")

    def test_incomplete_reverse_upgrade(self):
        self.dune[5]["legacy_first_passed"].remove("first_replay")
        self.reject("missing version check")


if __name__ == "__main__":
    unittest.main()
