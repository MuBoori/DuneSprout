"""The clean install must describe the binaries it actually exercised."""
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts/ci"
ROOT = SCRIPTS.parents[1]
NOTICES = {"DuneSprout-Apache-2.0.txt": ROOT / "LICENSE", "DuneSprout.md": ROOT / "bin/scaffold_licensing.md"}
DIGESTS = {name: hashlib.sha256(path.read_bytes()).hexdigest() for name, path in NOTICES.items()}
TERMS = ("starter-notices-v1 " + " ".join(DIGESTS.values())).encode("ascii")
checks = runpy.run_path(str(SCRIPTS / "candidate_checks.py"))
images = runpy.run_path(str(SCRIPTS / "native_images.py"))
sbom = images["sbom"]


def linux_document():
    pins, fixes = sbom.sources()
    packages = []
    for source, image in zip(pins, images["IMAGES"]["linux"], strict=True):
        lib = sbom.LAYOUT[source.name][1]
        digest = hashlib.sha256(image.encode()).hexdigest()
        package = sbom.identity(source, fixes)
        package["components"] = [
            dict(type="file", name="lib/" + image, hashes=sbom.sha256(digest),
                 properties=[dict(name="framework:symlink", value=f"lib/{lib}.so")]),
            dict(type="file", name=f"lib/pkgconfig/{lib}.pc", hashes=sbom.sha256("1"*64)),
        ]
        packages.append(package)
    return sbom.document(packages)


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
        (self.data / "starter-notices.txt").write_bytes(TERMS + b"\n")
        self.packages = b"ocaml 5.5.2\nopam-audit 0.0.2\npostgresql 5.4.0+framework1\n"
        (self.data / "opam.txt").write_bytes(self.packages)
        actual = hashlib.sha256(self.packages).hexdigest()
        upstream = hashlib.sha256(self.packages.replace(b"+framework1", b"")).hexdigest()
        self.report = f"opam-audit-v1 3 {actual} {upstream} {'a'*40}\n".encode()
        (self.data / "opam-audit.txt").write_bytes(self.report)
        self.native = images["encoded"](linux_document())
        (self.data / "native.cdx.json").write_bytes(self.native)
        self.linkage = self.data / "native-images.txt"
        self.linkage.write_text(images["receipt"]("linux", "installed",
                                                  hashlib.sha256(b"executable").hexdigest(), self.native))
        self.document = self.data / "installed.json"
        self.script = runpy.run_path(str(SCRIPTS / "install_inventory.py"))

    def record(self):
        with self.document.open("w") as stream, contextlib.redirect_stdout(stream):
            self.script["inventory"](self.prefix)
        with contextlib.redirect_stdout(io.StringIO()) as stream:
            self.script["summary"](self.data)
        return stream.getvalue().strip()

    def test_file_diagnostics_are_bounded_hashes_only(self):
        marker = "private-path\n::error::untrusted"
        (self.prefix / marker).write_bytes(b"private content")
        def report():
            self.record()
            with contextlib.redirect_stdout(io.StringIO()) as stream:
                self.script["fingerprints"](self.data)
            lines = stream.getvalue().splitlines()
            self.assertEqual(len(lines), 10)
            for line in lines:
                self.assertRegex(line, r"^install-file-v1 (native|prefix) [a-f0-9]{64} [a-f0-9]{64}$")
            return set(lines)
        before = report()
        self.assertEqual(before, report())
        (self.prefix / marker).chmod(0o755)
        after = report()
        self.assertEqual(len(before - after), 1)
        self.assertIn(hashlib.sha256(marker.encode()).hexdigest(), (before - after).pop())
        self.document.write_bytes(b'{"x":{},"x":{}}')
        with self.assertRaises(ValueError), contextlib.redirect_stdout(io.StringIO()):
            self.script["fingerprints"](self.data)
        self.document.write_text(json.dumps({str(i): {} for i in range(12000)}))
        with contextlib.redirect_stdout(io.StringIO()) as output, self.assertRaisesRegex(ValueError, "too many"):
            self.script["fingerprints"](self.data)
        self.assertEqual(output.getvalue(), "")

    def review_fixture(self):
        (self.prefix / "share").mkdir()
        (self.prefix / "share/notice").write_bytes(b"reviewed")
        lines = self.record().encode().splitlines()
        self.prefix = self.prefix.rename(self.data / "prefix")
        self.binary = self.prefix / "bin/framework-new"
        self.libraries = self.data / "native"
        self.libraries.mkdir()
        for name in images["IMAGES"]["linux"]:
            (self.libraries / name).write_bytes(name.encode())
        inventory, audit, native = checks["verify_inventory_log"](
            InstallLog.header + InstallLog.end + b"\n".join(lines) + b"\n", DIGESTS)
        self.candidate = self.root / "candidate.json"
        self.revision = "c" * 40
        self.receipt = dict(schema_version=1, repository="MuBoori/DuneSprout",
                            revision=self.revision, linux_install_sha256=inventory,
                            opam_audits={checks["INSTALL"]: audit}, starter_notice_sha256=DIGESTS,
                            native_image_sha256={checks["INSTALL"]: {"installed": native}})
        self.candidate.write_text(json.dumps(self.receipt))

    def verify(self):
        self.script["verify"](self.data, self.candidate, self.revision)

    def test_review_requires_each_native_library_and_no_unlisted_images(self):
        self.review_fixture()
        for path in sorted(self.libraries.iterdir()):
            original = path.read_bytes()
            path.write_bytes(original + b"changed")
            with self.subTest(image=path.name), self.assertRaises(ValueError):
                self.verify()
            path.unlink()
            with self.assertRaises(ValueError):
                self.verify()
            path.write_bytes(original)
        self.verify()
        (self.libraries / "unexpected.so").touch()
        with self.assertRaises(ValueError):
            self.verify()

    def test_retained_images_copy_link_targets_and_refuse_reuse(self):
        inputs = {}
        for name in images["IMAGES"]["linux"]:
            target = self.root / (name + ".real")
            target.write_bytes(name.encode())
            inputs[name] = self.root / name
            inputs[name].symlink_to(target)
        output = self.root / "private"
        paths = images["retain_images"](output, inputs.values())
        self.assertEqual([path.name for path in paths], list(inputs))
        self.assertEqual(set(paths), set(output.iterdir()))
        for path in paths:
            self.assertFalse(path.is_symlink())
            self.assertEqual(path.read_bytes(), path.name.encode())
        with self.assertRaises(FileExistsError):
            images["retain_images"](output, inputs.values())

    def test_linux_export_verifies_copies_before_issuing_receipt(self):
        # Synthetic loader output. Exercise actual inventories, hashes and file copies.
        root = self.root.resolve()
        pins, fixes = sbom.sources()
        loader = []
        for source, name in zip(pins, images["IMAGES"]["linux"], strict=True):
            directory, library = sbom.LAYOUT[source.name]
            lib = root / directory / "lib"
            (lib / "pkgconfig").mkdir(parents=True)
            version = sbom.identity(source, fixes)["version"]
            (lib / "pkgconfig" / (library + ".pc")).write_text(f"Version: {version}\n")
            (lib / name).write_bytes(name.encode())
            (lib / (library + ".so")).symlink_to(name)
            loader.append(f"{name} => {lib / name} (0x1234)")
        (root / "install/bin").mkdir()
        env = dict(FRAMEWORK_OPENSSL_PREFIX=str(root / "openssl"), PG_BINDIR=str(root / "install/bin"),
                   FRAMEWORK_ARGON2_PREFIX=str(root / "argon2"))
        verify = images["verify"]
        with (patch.object(sys, "platform", "linux"), patch.dict(os.environ, env),
              patch.dict(verify.__globals__, probe=lambda exe, platform: "\n".join(loader))):
            data = images["encoded"](sbom.build(root))
            actual = verify(self.binary, data, "installed", review_images=root / "review")
            self.assertEqual(actual, verify(self.binary, data, "installed"))
            with patch.object(images["shutil"], "copyfileobj", return_value=None):
                with self.assertRaisesRegex(ValueError, "native image digest mismatch"):
                    verify(self.binary, data, "installed", review_images=root / "incomplete")
            with self.assertRaisesRegex(ValueError, "installed Linux demo"):
                verify(self.binary, data, "dev", review_images=root / "wrong")
            self.assertFalse((root / "wrong").exists())

    def test_review_cannot_substitute_links_even_to_matching_library_bytes(self):
        self.review_fixture()
        library = self.libraries / "libpq.so.5"
        outside = library.rename(self.root / "copy")
        library.symlink_to(outside)
        with self.assertRaises(ValueError):
            self.verify()
        library.unlink()
        outside.rename(library)
        moved = self.libraries.rename(self.root / "outside")
        self.libraries.symlink_to(moved, target_is_directory=True)
        with self.assertRaises(ValueError):
            self.verify()

    def test_remeasure_review_files_against_a_separate_candidate(self):
        self.review_fixture()
        self.verify()
        for path in (self.binary, self.prefix / "share/notice", *self.data.glob("*.*")):
            original = path.read_bytes()
            path.write_bytes(original + b"x")
            with self.subTest(path=path.name), self.assertRaises(ValueError):
                self.verify()
            path.write_bytes(original)
        self.binary.chmod(0o700)
        with self.assertRaises(ValueError):
            self.verify()
        self.binary.chmod(0o755)
        extra = self.prefix / "unlisted"
        extra.touch()
        with self.assertRaises(ValueError):
            self.verify()
        extra.unlink()
        (self.prefix / "share/notice").unlink()
        with self.assertRaises(ValueError):
            self.verify()

    def test_updated_inventory_cannot_authorize_a_changed_installation(self):
        self.review_fixture()
        (self.prefix / "share/notice").write_bytes(b"replacement")
        self.record()  # Internally consistent, but no longer the reviewed installation.
        with self.assertRaises(ValueError):
            self.verify()

    def test_review_rejects_ambiguous_or_mismatched_external_evidence(self):
        self.review_fixture()
        body = self.candidate.read_text()
        for before, after in (("MuBoori/", "Elsewhere/"), (self.revision, "c"*39),
                              (self.revision, "d"*40), ('"schema_version": 1', '"schema_version": true'),
                              ('"revision":', '"revision":"old", "revision":'),
                              ('"installed.json":', '"installed.json":"bad", "installed.json":'),
                              ('"libpq":', '"libpq_changed":'), ('"packages": 3', '"packages": 4'),
                              ('"DuneSprout.md":', '"wrong":'), ('"bin/dsprout":', '"missing":')):
            self.candidate.write_text(body.replace(before, after))
            with self.subTest(field=before), self.assertRaises(ValueError):
                self.verify()

    def test_review_cli_rejects_symlinks_without_printing_paths(self):
        self.review_fixture()
        args = [sys.executable, "-IB", str(SCRIPTS / "install_inventory.py"), "verify",
                str(self.data), "--candidate", str(self.candidate), "--revision", self.revision]
        result = subprocess.run(args, capture_output=True, check=True)
        self.assertEqual(result.stdout, b"Linux installation matches candidate evidence.\n")
        directory = self.prefix / "share"
        outside = directory.rename(self.root / "outside")
        directory.symlink_to(outside, target_is_directory=True)
        for cmd in (args, args[:-2], args[:-4]):
            result = subprocess.run(cmd, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(result.stdout)
            self.assertNotIn(str(self.root).encode(), result.stderr)

    def test_evidence_binds_contents_modes_and_build_inputs(self):
        before = self.record()
        self.assertNotIn(str(self.root), self.document.read_text())
        self.assertEqual(before, self.record())
        self.assertIn(hashlib.sha256(b"executable").hexdigest(), before)
        self.assertIn(hashlib.sha256(self.document.read_bytes()).hexdigest(), before)
        self.assertIn(hashlib.sha256(self.native).hexdigest(), before)
        extra = self.prefix / "README"
        extra.write_bytes(b"extra")
        extra.chmod(0o644)
        after = self.record()
        self.assertNotEqual(before, after)
        extra.chmod(0o755)
        self.assertNotEqual(after, self.record())
        self.binary.write_bytes(b"changed")
        (self.prefix / "bin/dsprout").write_bytes(b"changed")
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

    def test_cli_alias_must_match(self):
        self.binary.write_bytes(b"different program")
        with self.assertRaises(ValueError):
            self.record()

    def test_notices_in_each_source_and_installed_profile(self):
        files = []
        for app in ("plain-notes", "private-notes"):
            paths = [self.root / app]
            for profile in ("dev", "release"):
                paths.append(self.root / f"installed-{app}-{profile}" / "share" / f"app-{app}")
            for path in paths:
                directory = path / "LICENSES"
                directory.mkdir(parents=True)
                for name, source in NOTICES.items():
                    file = directory / name
                    file.write_bytes(source.read_bytes())
                    files.append(file)
        verify = self.script["starter_notices"]
        self.assertEqual(verify(self.root), TERMS + b"\n")
        # A directory link must not let one successful profile stand in for another.
        release = self.root / "installed-private-notes-release"
        release.rename(self.root / "saved-release")
        release.symlink_to("installed-private-notes-dev", target_is_directory=True)
        with self.assertRaises(ValueError):
            verify(self.root)
        release.unlink()
        (self.root / "saved-release").rename(release)
        for file in files:
            with self.subTest(file=file.relative_to(self.root)):
                content = file.read_bytes()
                file.write_bytes(content[:-1])
                with self.assertRaises(ValueError):
                    verify(self.root)
                file.unlink()
                with self.assertRaises((OSError, ValueError)):
                    verify(self.root)
                file.symlink_to(NOTICES[file.name])
                with self.assertRaises(ValueError):
                    verify(self.root)
                file.unlink()
                file.write_bytes(content)

    def test_summary_rechecks_starter_notices(self):
        self.assertIn(TERMS.decode(), self.record())
        for bad in (TERMS, TERMS + b"\n" + TERMS + b"\n", TERMS.replace(TERMS.split()[1], b"a"*64) + b"\n"):
            (self.data / "starter-notices.txt").write_bytes(bad)
            with self.assertRaises(ValueError):
                self.record()

    def test_rejects_non_inventory_in_place_of_native_sbom(self):
        (self.data / "native.cdx.json").write_bytes(b"native")
        with self.assertRaises(ValueError):
            self.record()

    def test_requires_demo_linkage_record(self):
        self.linkage.unlink()
        with self.assertRaises((OSError, ValueError)):
            self.record()
        self.linkage.symlink_to("opam-audit.txt")
        with self.assertRaises(ValueError):
            self.record()

    def test_linkage_must_match_demo_inventory_and_each_library(self):
        original = self.linkage.read_bytes()
        for field in original.split()[3:]:
            self.linkage.write_bytes(original.replace(field, b"0"*64))
            with self.assertRaises(ValueError):
                self.record()
        self.linkage.write_bytes(original)
        (self.prefix / "bin/framework-demo").write_bytes(b"different demo")
        with self.assertRaises(ValueError):
            self.record()

    def test_validates_pins_and_aliases_even_if_inventory_digest_is_refreshed(self):
        for change in ("patch", "version", "alias", "duplicate", "missing", "wrong-hash"):
            doc = linux_document()
            openssl = doc["components"][0]
            file = openssl["components"][0]
            if change == "patch":
                openssl["externalReferences"].pop()
            elif change == "version":
                openssl["version"] = "unreviewed"
            elif change == "alias":
                file["properties"][0]["value"] = "lib/unexpected.so"
            elif change == "duplicate":
                openssl["components"].append(file)
            elif change == "missing":
                doc["components"].pop()
            else:
                file["hashes"][0]["content"] = "invalid"
            with self.subTest(change=change), self.assertRaises(ValueError):
                images["recorded_images"](images["encoded"](doc), "linux")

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


class ImageSelection(unittest.TestCase):
    def test_darwin_shared_cache_cannot_replace_the_provisioned_crypto_image(self):
        with tempfile.TemporaryDirectory() as tmp:
            expected = {}
            for name in images["IMAGES"]["darwin"]:
                path = Path(tmp) / name
                path.touch()
                expected[name.partition(".")[0]] = path
            cached = "dyld[23]: <0D36-432D> /usr/lib/libcrypto.46.dylib"
            loaded = [f"dyld[23]: {path}" for path in expected.values()]
            verify = images["selected"]
            for trace in ([cached, *loaded], [*loaded, cached]):
                verify("\n".join(trace), "darwin", expected)
            other = Path(tmp) / "libcrypto.46.dylib"
            other.touch()
            for trace in ([cached, *loaded[1:]], [cached, *loaded, loaded[0]],
                          [*loaded, f"dyld[23]: {other}"]):
                with self.assertRaises(ValueError):
                    verify("\n".join(trace), "darwin", expected)

    def test_require_a_single_resolution_per_pinned_library(self):
        with tempfile.TemporaryDirectory() as tmp:
            for platform, names in images["IMAGES"].items():
                expected = {}
                lines = []
                for name in names:
                    path = Path(tmp) / name
                    path.touch()
                    expected[name.split(".")[0]] = path
                    lines.append(f"\t{name} => {path} (0x00007fea5a783000)" if platform == "linux"
                                 else f"dyld[23]: <0D36-432D> {path}")
                verify = images["selected"]
                verify("\n".join(lines), platform, expected)
                wrong = lines[1].replace(str(expected["libpq"]), str(expected["libcrypto"]))
                for changed in ([], lines[:-1], lines + lines[:1], [lines[0], wrong, lines[2]]):
                    with self.subTest(platform=platform), self.assertRaises(ValueError):
                        verify("\n".join(changed), platform, expected)


class InstallLog(unittest.TestCase):
    header = b'##[group]Run python3 -I scripts/ci/install_inventory.py summary "$RUNNER_TEMP/inventory"\n'
    fields = b" ".join(digit*64 for digit in (b"a", b"b", b"a", b"d", b"e", b"f"))
    end = b"##[endgroup]\n"
    report = b"opam-audit-v1 123 " + b"f"*64 + b" " + b"e"*64 + b" " + b"1"*40
    native = b"native-images-v1 linux installed " + b" ".join(c*64 for c in (b"b", b"e", b"1", b"2", b"3"))
    output = b"linux-install-v3 " + fields + b"\n" + report + b"\n" + native + b"\n" + TERMS

    def test_summary_can_only_come_from_expected_step(self):
        line = self.header + b"shell: bash\n" + self.end + self.output + b"\n"
        result, audit, linkage = checks["verify_inventory_log"](b"2026-12-31T03:00:00.000Z " + line, DIGESTS)
        self.assertEqual(linkage["libpq"], "2"*64)
        self.assertEqual(audit["installed_sha256"], result["opam.txt"])
        self.assertEqual(audit["packages"], 123)
        self.assertEqual(result["bin/dsprout"], "a"*64)
        self.assertEqual(result["bin/framework-demo"], "b"*64)
        self.assertEqual(result["bin/framework-new"], "a"*64)
        self.assertEqual(result["installed.json"], "d"*64)
        self.assertEqual(result["native.cdx.json"], "e"*64)
        self.assertEqual(result["opam.txt"], "f"*64)
        for data in (b"", self.output, line * 2, line[:-4], line.replace(self.end, b""),
                     line.replace(self.fields, self.fields.replace(b"a"*64, b"c"*64, 1)),
                     line.replace(TERMS, b""), line + TERMS + b"\n",
                     line.replace(TERMS, b"##[group]Run unrelated\n" + TERMS),
                     *(line.replace(value.encode(), b"0"*64) for value in DIGESTS.values()),
                     line.replace(self.output, b"linux-install-v1 " + self.fields),
                     line.replace(self.native, b"").replace(b"linux-install-v3", b"linux-install-v2"),
                     line.replace(self.native, self.native.replace(b"b"*64, b"0"*64)),
                     line.replace(self.native, self.native.replace(b"e"*64, b"0"*64)),
                     line.replace(self.native, self.native.replace(b"linux", b"darwin")),
                     line + self.native + b"\n",
                     line.replace(self.report, b""), line + self.report + b"\n",
                     line.replace(self.report, self.report.replace(b"f"*64, b"a"*64)),
                     line.replace(self.report, b"##[group]Run unrelated\n" + self.report),
                     line.replace(self.end, self.end + b"untrusted\n"),
                     line.replace(self.output, self.output + b" extra")):
            with self.assertRaises(ValueError):
                checks["verify_inventory_log"](data, DIGESTS)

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
