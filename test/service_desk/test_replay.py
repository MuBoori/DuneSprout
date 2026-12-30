"""Reject incomparable sessions and incomplete regression evidence."""
import unittest

from replay import compare, read


class ReplayTest(unittest.TestCase):
    def setUp(self):
        self.first = read("maintenance.json")
        self.replay = read("replay.json")

    def reject(self, reason):
        with self.assertRaisesRegex(ValueError, reason):
            compare(self.first, self.replay)

    def test_model_changed(self):
        self.replay["model_sha256"] = "0" * 64
        self.reject("different model")

    def test_different_brief(self):
        self.replay["trials"][0]["brief"] = "0" * 64
        self.reject("inconsistent maintenance brief")

    def test_duplicate_hidden_targets(self):
        self.replay["trials"][-1]["hidden_targets"]["close"] = 14
        self.reject("distinct prefilled targets")

    def test_rule_only_hides_the_button(self):
        self.replay["mutation"]["without_close"]["direct_post"] = 303
        self.reject("rule mutation")


if __name__ == "__main__":
    unittest.main()
