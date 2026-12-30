"""Check benchmark output ownership on a real filesystem without running load."""
from contextlib import redirect_stdout
from hashlib import sha256
from io import StringIO
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import measure


class BenchmarkOutputs(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.rows = self.root / "result.jsonl"
        self.metadata = self.root / "result.metadata.json"
        (self.root / "baseline-server").write_bytes(b"server fixture")
        (self.root / "loadgen-bin").write_bytes(b"client fixture")

    def drive(self, samples=(), mode="allocation"):
        args = ["measure.py", mode, str(self.rows), "--fixtures", str(self.root), "--quiet-window-confirmed"]
        with patch.object(sys, "argv", args), patch.object(measure, "WORK", self.root), \
                patch.object(measure, "sample", side_effect=samples), redirect_stdout(StringIO()):
            measure.main()

    def test_existing_pair_is_preserved(self):
        self.rows.write_bytes(b"original rows\r\n")
        self.metadata.write_bytes(b"original metadata\r\n")
        with self.assertRaises(FileExistsError):
            self.drive()
        self.assertEqual(self.rows.read_bytes(), b"original rows\r\n")
        self.assertEqual(self.metadata.read_bytes(), b"original metadata\r\n")

    def test_existing_rows_never_gain_foreign_metadata(self):
        self.rows.write_bytes(b"original rows\n")
        with self.assertRaises(FileExistsError):
            self.drive()
        self.assertEqual(self.rows.read_bytes(), b"original rows\n")
        self.assertFalse(self.metadata.exists())

    def test_existing_metadata_does_not_leave_new_rows(self):
        self.metadata.write_bytes(b"original metadata\n")
        with self.assertRaises(FileExistsError):
            self.drive([{"requests_per_second": 1}] * 4)
        self.assertEqual(self.metadata.read_bytes(), b"original metadata\n")
        self.assertFalse(self.rows.exists())

    def test_fresh_pair_records_run_identity_and_rows(self):
        self.drive([{"requests_per_second": n} for n in range(4)])
        got = [json.loads(line) for line in self.rows.read_text().splitlines()]
        self.assertEqual([r["requests_per_second"] for r in got], [0, 1, 2, 3])
        meta = json.loads(self.metadata.read_text())
        self.assertEqual(meta["binary_sha256"], {"baseline": sha256(b"server fixture").hexdigest()})
        self.assertEqual(meta["client_sha256"], sha256(b"client fixture").hexdigest())

    def test_mixed_servers_report_their_actual_limits(self):
        for name in ("candidate-server", "laravel-go-server"):
            (self.root / name).write_bytes(b"server fixture")
        self.drive([{"requests_per_second": 1}] * 54, mode="final")
        meta = json.loads(self.metadata.read_text())
        self.assertNotIn("connection_cap", meta)
        self.assertEqual(meta["max_concurrent_connections"],
                         {"baseline": 128, "candidate": 128, "go": None})
        self.assertEqual(meta["max_responses_per_connection"], {"reuse": 16, "close": 1})

    def test_sampling_failure_preserves_matching_partial_evidence(self):
        with self.assertRaisesRegex(RuntimeError, "sample interrupted"):
            self.drive([{"requests_per_second": 17}, RuntimeError("sample interrupted")])
        self.assertEqual(json.loads(self.rows.read_text()), {"requests_per_second": 17, "round": 1})
        self.assertEqual(json.loads(self.metadata.read_text())["mode"], "allocation")


if __name__ == "__main__":
    unittest.main()
