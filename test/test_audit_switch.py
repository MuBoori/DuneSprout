"""Exercise both advisory decisions without uploading any switch contents."""
import hashlib
from pathlib import Path
import runpy
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/audit_switch.py"
EXPORT = (b'installed: [\n  "postgresql.5.4.0+framework1"\n  "ocaml.5.5.2"\n'
          b'  "opam-audit.0.0.2"\n  "example.1+framework1"\n]\n')


class AuditSwitch(unittest.TestCase):
    def audit(self, statuses=(0, 0), revisions=("a"*40, "a"*40), export=EXPORT):
        self.inputs = []

        def scan(path, home):
            index = len(self.inputs)
            self.inputs.append(path.read_bytes())
            return statuses[index], revisions[index]

        with tempfile.TemporaryDirectory() as tmp:
            return runpy.run_path(str(SCRIPT))["audit"](Path(tmp), export, scan)

    def test_project_only_the_installed_binding(self):
        packages, summary = self.audit()
        self.assertEqual(self.inputs, [EXPORT, EXPORT.replace(b"5.4.0+framework1", b"5.4.0")])
        expected = b"example 1+framework1\nocaml 5.5.2\nopam-audit 0.0.2\npostgresql 5.4.0+framework1\n"
        self.assertEqual(packages, expected)
        actual = hashlib.sha256(expected).hexdigest()
        upstream = hashlib.sha256(expected.replace(b"5.4.0+framework1", b"5.4.0")).hexdigest()
        self.assertEqual(summary, f"opam-audit-v1 4 {actual} {upstream} {'a'*40}\n".encode())

    def test_failure_of_either_audit_blocks_evidence(self):
        for pair in ((1, 0), (0, 1), (123, 0), (0, 125), (1, 1)):
            with self.subTest(statuses=pair), self.assertRaises(ValueError):
                self.audit(statuses=pair)
            self.assertEqual(len(self.inputs), 2)
        with self.assertRaises(ValueError):
            self.audit(revisions=("a"*40, "b"*40))

    def test_similar_package_name_remains_untouched(self):
        data = EXPORT.replace(b"example.1+framework1", b"extra-postgresql.5.4.0+framework1")
        packages, _ = self.audit(export=data)
        self.assertIn(b"extra-postgresql 5.4.0+framework1\n", packages)
        self.assertIn(b"extra-postgresql.5.4.0+framework1", self.inputs[1])

    def test_reject_ambiguous_or_unreviewed_inputs_before_scan(self):
        for changed in (EXPORT * 2, EXPORT.replace(b"5.5.2", b"5.4.1"),
                        EXPORT.replace(b"0.0.2", b"0.0.3"),
                        EXPORT.replace(b"example.1+framework1", b"ocaml.5.5.3"),
                        EXPORT.replace(b"example.1+framework1", b"missing-version")):
            with self.assertRaises(ValueError):
                self.audit(export=changed)
            self.assertEqual(self.inputs, [])


if __name__ == "__main__":
    unittest.main()
