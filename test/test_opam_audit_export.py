"""The advisory projection preserves every byte outside the installed binding identity."""

from pathlib import Path
import runpy
import sys
import unittest

DERIVE = runpy.run_path(str(Path(sys.argv.pop(1)).resolve()))["upstream_export"]


class AdvisoryExport(unittest.TestCase):
    def test_one_reviewed_binding_is_mapped(self):
        first = (b'opam-version: "2.0"\nroots: ["postgresql.5.4.0+framework1"]\n'
                 b'installed: [\n  "example.1+framework1"\n  "')
        tail = (b'"\n]\npackage "postgresql" {\n'
                b'checksum: "sha256=unaffected-advisory-metadata"\n}\n')
        actual = first + b"postgresql.5.4.0+framework1" + tail
        expected = first + b"postgresql.5.4.0" + tail
        self.assertEqual(DERIVE(actual), expected)

    def test_unexpected_missing_and_duplicate_bindings_fail(self):
        for identities in ([], ["postgresql.5.4.0"], ["postgresql.5.4.0+other"],
                           ["postgresql.5.4.0+framework1", "postgresql.5.4.0+framework1"]):
            with self.subTest(identities=identities):
                entries = "".join(f'  "{identity}"\n' for identity in identities)
                with self.assertRaisesRegex(ValueError, "expected one installed PostgreSQL"):
                    DERIVE(f"installed: [\n{entries}]\n".encode())

    def test_ambiguous_export_fails(self):
        with self.assertRaisesRegex(ValueError, "expected one installed package list"):
            DERIVE(b"installed: [\n]\ninstalled: [\n]\n")


if __name__ == "__main__":
    unittest.main()
