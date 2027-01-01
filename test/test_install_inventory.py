"""The clean install must describe the binaries it actually exercised."""
import contextlib
import hashlib
import io
import json
from pathlib import Path
import runpy
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts/ci"
checks = runpy.run_path(str(SCRIPTS / "candidate_checks.py"))


class Inventory(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.prefix = self.root / "prefix"
        (self.prefix / "bin").mkdir(parents=True)
        for name in ("dsprout", "framework-demo", "framework-new"):
            self.binary = self.prefix / "bin" / name
            self.binary.write_bytes(b"executable")
            self.binary.chmod(0o755)
        self.data = self.root / "inventory"
        self.data.mkdir()
        self.packages = b"ocaml 5.5.2\nopam-audit 0.0.2\npostgresql 5.4.0+framework1\n"
        (self.data / "opam.txt").write_bytes(self.packages)
        actual = hashlib.sha256(self.packages).hexdigest()
        upstream = hashlib.sha256(self.packages.replace(b"+framework1", b"")).hexdigest()
        self.report = f"opam-audit-v1 3 {actual} {upstream} {'a'*40}\n".encode()
        (self.data / "opam-audit.txt").write_bytes(self.report)
        (self.data / "native.cdx.json").write_bytes(b"native")
        self.document = self.data / "installed.json"
        self.script = runpy.run_path(str(SCRIPTS / "install_inventory.py"))

    def record(self):
        with self.document.open("w") as stream, contextlib.redirect_stdout(stream):
            self.script["inventory"](self.prefix)
        with contextlib.redirect_stdout(io.StringIO()) as stream:
            self.script["summary"](self.data)
        return stream.getvalue().strip()

    def test_evidence_binds_contents_modes_and_build_inputs(self):
        before = self.record()
        self.assertNotIn(str(self.root), self.document.read_text())
        self.assertEqual(before, self.record())
        self.assertIn(hashlib.sha256(b"executable").hexdigest(), before)
        self.assertIn(hashlib.sha256(self.document.read_bytes()).hexdigest(), before)
        self.assertIn(hashlib.sha256(b"native").hexdigest(), before)
        extra = self.prefix / "README"
        extra.write_bytes(b"extra")
        extra.chmod(0o644)
        after = self.record()
        self.assertNotEqual(before, after)
        extra.chmod(0o755)
        self.assertNotEqual(after, self.record())
        self.binary.write_bytes(b"changed")
        self.assertIn(hashlib.sha256(b"changed").hexdigest(), self.record())

    def test_requires_real_executables_and_refuses_symlinks(self):
        self.binary.chmod(0o644)
        with self.assertRaises(ValueError):
            self.record()
        self.binary.unlink()
        with self.assertRaises(ValueError):
            self.record()
        self.binary.symlink_to("dsprout")
        with self.assertRaises(ValueError):
            self.record()

    def test_switch_evidence_is_required_and_bound_to_inventory(self):
        self.assertIn(self.report.decode().strip(), self.record())
        audit = self.data / "opam-audit.txt"
        for change in (self.report * 2, self.report.replace(b" 3 ", b" 4 "),
                       self.report.replace(self.report.split()[3], b"b"*64),
                       self.report.replace(b"a"*40, b"unexpected")):
            audit.write_bytes(change)
            with self.assertRaises(ValueError):
                self.record()
        audit.write_bytes(self.report)
        (self.data / "opam.txt").write_bytes(self.packages + b"x509 1.3.0\n")
        with self.assertRaises(ValueError):
            self.record()
        (self.data / "opam.txt").write_bytes(self.packages)
        audit.unlink()
        with self.assertRaises((OSError, ValueError)):
            self.record()

    def test_rejects_incomplete_inventory_and_unsafe_log_values(self):
        self.record()
        body = json.loads(self.document.read_text())
        body["bin/dsprout"]["sha256"] = "invalid\nuntrusted"
        self.document.write_text(json.dumps(body))
        with self.assertRaises(ValueError):
            self.script["summary"](self.data)
        (self.data / "opam.txt").write_bytes(b"")
        with self.assertRaises(ValueError):
            self.record()


class InstallLog(unittest.TestCase):
    header = b'##[group]Run python3 -I scripts/ci/install_inventory.py summary "$RUNNER_TEMP/inventory"\n'
    fields = b" ".join(bytes([n])*64 for n in range(97, 103))
    end = b"##[endgroup]\n"
    report = b"opam-audit-v1 123 " + b"f"*64 + b" " + b"e"*64 + b" " + b"1"*40
    output = b"linux-install-v2 " + fields + b"\n" + report

    def test_summary_can_only_come_from_expected_step(self):
        line = self.header + b"shell: bash\n" + self.end + self.output + b"\n"
        result, audit = checks["verify_inventory_log"](b"2026-12-31T03:00:00.000Z " + line)
        self.assertEqual(audit["installed_sha256"], result["opam.txt"])
        self.assertEqual(audit["packages"], 123)
        self.assertEqual(result["bin/dsprout"], "a"*64)
        self.assertEqual(result["bin/framework-demo"], "b"*64)
        self.assertEqual(result["bin/framework-new"], "c"*64)
        self.assertEqual(result["installed.json"], "d"*64)
        self.assertEqual(result["native.cdx.json"], "e"*64)
        self.assertEqual(result["opam.txt"], "f"*64)
        for data in (b"", self.output, line * 2, line[:-4], line.replace(self.end, b""),
                     line.replace(self.output, b"linux-install-v1 " + self.fields),
                     line.replace(self.report, b""), line + self.report + b"\n",
                     line.replace(self.report, self.report.replace(b"f"*64, b"a"*64)),
                     line.replace(self.report, b"##[group]Run unrelated\n" + self.report),
                     line.replace(self.end, self.end + b"untrusted\n"),
                     line.replace(self.output, self.output + b" extra")):
            with self.assertRaises(ValueError):
                checks["verify_inventory_log"](data)

    def test_matrix_requires_two_audits_in_the_right_step(self):
        header = b"##[group]Run python3 -I scripts/ci/audit_switch.py\n"
        line = header + self.end + self.report + b"\n"
        verify = checks["verify_switch_log"]
        self.assertEqual(verify(line)["advisory_revision"], "1"*40)
        for changed in (line * 2, line + self.report, line.replace(header, self.header),
                        line.replace(b" 123 ", b" 0 "), line.replace(b"e"*64, b"f"*64),
                        line.replace(self.end, self.end + b"##[group]Run another step\n")):
            with self.assertRaises(ValueError):
                verify(changed)


if __name__ == "__main__":
    unittest.main()
