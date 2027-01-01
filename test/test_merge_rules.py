"""Exercise the main ruleset audit offline. No GitHub credentials needed."""
from pathlib import Path
import runpy
import unittest


audit = runpy.run_path(str(Path(__file__).resolve().parents[1] / "scripts/ci/merge_rules.py"))
CONTEXTS = ("GitHub no-reply emails", "Clean Linux install", "check (ubuntu-latest)", "check (macos-latest)")


def checks(names):
    return {"type": "required_status_checks", "parameters": {
        "strict_required_status_checks_policy": True,
        "required_status_checks": [{"context": name, "integration_id": 15368} for name in names],
    }}


def review(count=1):
    return {"type": "pull_request", "parameters": {"required_approving_review_count": count}}


class MergeRules(unittest.TestCase):
    def test_checks_can_span_active_rules_and_pages(self):
        pages = [[checks(CONTEXTS[:1])], [checks(CONTEXTS[1:]), review(), {"type": "deletion"}]]
        self.assertEqual(audit["missing"](pages), [])

    def test_privacy_alone_does_not_enforce_ci_or_review(self):
        rule = checks(CONTEXTS[:1])
        rule["parameters"]["strict_required_status_checks_policy"] = False
        self.assertCountEqual(audit["missing"]([[rule]]), [*CONTEXTS[1:], "approval", "up-to-date branch"])

    def test_each_check_must_be_required_from_actions(self):
        for name in CONTEXTS:
            for source in (None, -1, 17, "15368", 15368.0):
                rule = checks(CONTEXTS)
                item = rule["parameters"]["required_status_checks"][CONTEXTS.index(name)]
                item["integration_id"] = source
                with self.subTest(name=name, source=source):
                    self.assertEqual(audit["missing"]([[rule, review()]]), [name])

    def test_review_and_freshness_cannot_be_inferred_from_check_names(self):
        for count in (0, False, True, "1"):
            rule = checks(CONTEXTS)
            rule["parameters"]["strict_required_status_checks_policy"] = "true"
            self.assertCountEqual(audit["missing"]([[rule, review(count)]]), ["approval", "up-to-date branch"])

    def test_empty_or_malformed_rules_cannot_pass(self):
        self.assertTrue(audit["missing"]([[]]))
        for data in ([], {}, [None], [[{}]], [[{"type": "required_status_checks"}]]):
            with self.subTest(data=data), self.assertRaises(ValueError):
                audit["missing"](data)


if __name__ == "__main__":
    unittest.main()
