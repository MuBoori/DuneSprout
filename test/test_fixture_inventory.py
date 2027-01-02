"""Match each shipped crypto fixture to one source row and file digest."""
import hashlib
from pathlib import Path
import re
import unittest


def verify(directory):
    rows = {}
    for line in (directory / "README.md").read_text(encoding="utf-8").splitlines():
        if not line.startswith("| `") or ".json`" not in line:
            continue
        match = re.fullmatch(r"\| `([^/`]+\.json)` \| ([^|]+) \| `([0-9a-f]{64})` \|", line)
        if not match or not match[2].strip() or match[1] in rows:
            raise ValueError("invalid or duplicate crypto fixture record")
        rows[match[1]] = match[3]
    files = {p.name: hashlib.sha256(p.read_bytes()).hexdigest()
             for p in directory.glob("*.json")}
    if not files or files.keys() != rows.keys():
        raise ValueError("crypto fixture inventory does not match the shipped JSON files")
    if files != rows:
        raise ValueError("crypto fixture contents differ from the recorded SHA-256")


class FixtureInventory(unittest.TestCase):
    def test_shipped_fixtures(self):
        verify(Path(__file__).parent / "fixtures/crypto")

    def test_missing_stale_duplicate_and_unlisted_records(self):
        import tempfile

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            manifest = root / "README.md"
            data = b"{}\n"
            (root / "example.json").write_bytes(data)
            row = f"| `example.json` | Example source | `{hashlib.sha256(data).hexdigest()}` |\n"
            manifest.write_text(row)
            verify(root)
            for changed in ("", row * 2, row.replace("Example source", ""),
                            row.replace("example.json", "other.json")):
                manifest.write_text(changed)
                with self.assertRaises(ValueError):
                    verify(root)
            manifest.write_text(row)
            (root / "example.json").write_bytes(b"{}")
            with self.assertRaises(ValueError):
                verify(root)


if __name__ == "__main__":
    unittest.main()
