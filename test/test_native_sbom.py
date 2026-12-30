"""Check deterministic native inventory, file digests and confined linker aliases."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(sys.argv.pop()).resolve()


class InventoryTests(unittest.TestCase):
    def setUp(self):
        case = tempfile.TemporaryDirectory()
        self.addCleanup(case.cleanup)
        self.base = Path(case.name)
        self.root = self.base / "installed"
        pins = json.loads((SCRIPT.parents[1] / "config/native-dependencies.json").read_text())
        pins["openssl"]["version"] += "+" + pins["openssl_backports"]["build"]
        suffix = ".dylib" if sys.platform == "darwin" else ".so"
        for name, pin, library in (("openssl", "openssl", "libcrypto"), ("install", "postgresql", "libpq"),
                                   ("argon2", "argon2", "libargon2")):
            lib = self.root / name / "lib"
            (lib / "pkgconfig").mkdir(parents=True)
            (lib / "pkgconfig" / (library + ".pc")).write_text("Version: " + pins[pin]["version"] + "\n")
            (lib / (library + suffix)).write_bytes(b"native fixture")
            (lib / "fixture").write_bytes(name.encode())

    def run_tool(self):
        return subprocess.run([sys.executable, "-B", SCRIPT, "--native-root", self.root],
                              capture_output=True, check=False, timeout=10)

    def test_inventory(self):
        (self.root / "install/lib/alias").symlink_to("fixture")
        result = self.run_tool()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, self.run_tool().stdout)
        self.assertNotIn(bytes(str(self.root), "utf-8"), result.stdout)
        doc = json.loads(result.stdout)
        self.assertEqual(doc["bomFormat"], "CycloneDX")
        parents = {entry["name"]: entry for entry in doc["components"]}
        self.assertEqual(set(parents), {"openssl", "postgresql", "phc-winner-argon2"})
        self.assertEqual(parents["openssl"]["version"], "3.5.10+ds.1")
        self.assertEqual(len(parents["openssl"]["externalReferences"]), 7)
        pg = parents["postgresql"]
        file = next(component for component in pg["components"] if component["name"] == "lib/fixture")
        self.assertEqual(file["name"], "lib/fixture")
        self.assertEqual(file["hashes"][0]["content"], hashlib.sha256(b"install").hexdigest())
        self.assertEqual(file["properties"][0]["value"], "lib/alias")
        self.assertNotEqual(pg["externalReferences"][0]["hashes"], file["hashes"])
        (self.root / "install/lib/fixture").write_bytes(b"changed")
        self.assertNotEqual(result.stdout, self.run_tool().stdout)

    def test_directory_aliases_and_special_files(self):
        lib = self.root / "install/lib"
        indirect = lib / "metadata"
        indirect.symlink_to("pkgconfig", target_is_directory=True)
        result = self.run_tool()
        self.assertEqual(result.returncode, 0, result.stderr)
        pg = next(p for p in json.loads(result.stdout)["components"] if p["name"] == "postgresql")
        self.assertEqual(pg["properties"], [{"name": "framework:directory-symlink",
                                            "value": json.dumps(["lib/metadata", "lib/pkgconfig"])}])
        self.assertFalse(any(f["name"].startswith("lib/metadata/") for f in pg["components"]))
        indirect.unlink()
        indirect.symlink_to(self.base, target_is_directory=True)
        self.assertNotEqual(self.run_tool().returncode, 0)
        indirect.unlink()
        os.mkfifo(lib / "unexpected")
        denied = self.run_tool()
        self.assertNotEqual(denied.returncode, 0)
        self.assertEqual(denied.stdout, b"")

    def test_unconfined_and_missing(self):
        outside = self.base / "unrelated"
        outside.write_bytes(b"private fixture")
        link = self.root / "install/lib/alias"
        link.symlink_to(outside)
        denied = self.run_tool()
        self.assertNotEqual(denied.returncode, 0)
        self.assertEqual(denied.stdout, b"")
        link.unlink()
        link.symlink_to("missing")
        self.assertNotEqual(self.run_tool().returncode, 0)
        link.unlink()
        version = self.root / "openssl/lib/pkgconfig/libcrypto.pc"
        version.write_text("Version: other\n")
        self.assertNotEqual(self.run_tool().returncode, 0)
        version.unlink()
        self.assertNotEqual(self.run_tool().returncode, 0)


if __name__ == "__main__":
    unittest.main()
