"""Exercise native fixture selection without starting a browser or database."""

from contextlib import redirect_stdout
import errno
from io import StringIO
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import test_account_browser as browser


class BrowserCleanup(unittest.TestCase):
    def test_recreated_profile_is_removed_before_interrupt_propagates(self):
        with tempfile.TemporaryDirectory() as owner:
            sentinel = Path(owner) / "unrelated"
            sentinel.touch()
            writes = []

            def late_writer(_delay):
                if not writes and not Path(root).exists():
                    profile.mkdir(parents=True)
                    (profile / "late-write").touch()
                    writes.append(profile)

            with patch.object(browser.time, "sleep", late_writer), self.assertRaises(SystemExit) as stopped:
                with browser.chrome_directory(owner) as root:
                    profile = Path(root) / "profile"
                    profile.mkdir()
                    browser.unwind_on_termination(None, None)
            self.assertEqual(stopped.exception.code, 128 + browser.signal.SIGTERM)
            self.assertEqual(writes, [profile])
            self.assertEqual(list(Path(owner).iterdir()), [sentinel])

    def test_persistent_recreation_after_success_is_bounded_and_fails(self):
        remove = browser.shutil.rmtree
        with tempfile.TemporaryDirectory() as owner:
            def recreate(path):
                remove(path)
                (Path(path) / "profile").mkdir(parents=True)

            with (patch.object(browser.shutil, "rmtree", side_effect=recreate) as deletion,
                  patch.object(browser.time, "sleep"), self.assertRaises(OSError) as caught):
                with browser.chrome_directory(owner):
                    pass
            self.assertEqual(caught.exception.errno, errno.ENOTEMPTY)
            self.assertEqual(deletion.call_count, 6)

    def test_late_profile_write_is_removed_without_touching_a_sibling(self):
        remove = browser.shutil.rmtree
        with tempfile.TemporaryDirectory() as owner:
            sentinel = Path(owner) / "unrelated"
            sentinel.touch()
            calls = []

            def race(path):
                calls.append(path)
                if len(calls) == 1:
                    (Path(path) / "late-write").touch()
                    raise OSError(errno.ENOTEMPTY, "profile busy")
                remove(path)

            with patch.object(browser.shutil, "rmtree", race), patch.object(browser.time, "sleep"):
                with browser.chrome_directory(owner) as root:
                    self.assertEqual(Path(root).parent, Path(owner))
            self.assertEqual(calls, [root, root])
            self.assertFalse(Path(root).exists())
            self.assertTrue(sentinel.exists())

    def test_cleanup_fails_on_persistent_writes_or_unrelated_errors(self):
        for code in (errno.ENOTEMPTY, errno.EACCES):
            with self.subTest(code=code), tempfile.TemporaryDirectory() as owner:
                with (patch.object(browser.shutil, "rmtree", side_effect=OSError(code, "busy")) as remove,
                      patch.object(browser.time, "sleep"), self.assertRaises(OSError) as caught):
                    with browser.chrome_directory(owner):
                        pass
                self.assertEqual(caught.exception.errno, code)
                self.assertEqual(remove.call_count, 6 if code == errno.ENOTEMPTY else 1)


class BrowserSelection(unittest.TestCase):
    def setUp(self):
        owned = tempfile.TemporaryDirectory()
        self.addCleanup(owned.cleanup)
        self.root = Path(owned.name).resolve()
        self.selected = self.root / "Selected Chrome"
        self.selected.touch()
        self.selected.chmod(0o700)
        self.argv = ["cli", "setup", "observed"]

    def test_explicit_executable_path_is_preserved(self):
        with patch.object(browser.shutil, "which") as discover:
            self.assertEqual(browser.browser_binary(str(self.selected)), str(self.selected))
            discover.assert_not_called()

    def test_explicit_invalid_path_fails_both_modes(self):
        non_executable = self.root / "not executable"
        non_executable.touch(mode=0o600)
        with patch.object(browser, "MAC_CHROME", self.selected):
            for invalid in (self.root, non_executable, self.root / "missing Chrome"):
                for flags in ([], ["--if-installed"]):
                    with self.subTest(invalid=invalid.name, flags=flags):
                        with self.assertRaisesRegex(SystemExit, "^Selected Chrome executable is unavailable$"):
                            browser.main([*self.argv, f"--chrome={invalid}", *flags])

    def test_empty_selection_uses_default_discovery(self):
        with patch.object(browser, "MAC_CHROME", self.selected):
            self.assertEqual(browser.browser_binary(""), str(self.selected))
        with (
            patch.object(browser, "MAC_CHROME", self.root / "missing"),
            patch.object(browser.shutil, "which", side_effect=[None, str(self.selected)]) as discover,
        ):
            self.assertEqual(browser.browser_binary(""), str(self.selected))
            self.assertEqual([call.args for call in discover.call_args_list], [("google-chrome",), ("chromium",)])

    def test_optional_entry_can_omit_unavailable_automatic_browser(self):
        with (
            patch.object(browser, "MAC_CHROME", self.root / "missing"),
            patch.object(browser.shutil, "which", return_value=None),
        ):
            with self.assertRaisesRegex(SystemExit, "Native account gate needs Chrome/Chromium"):
                browser.main([*self.argv, "--chrome="])
            output = StringIO()
            with redirect_stdout(output):
                browser.main([*self.argv, "--chrome=", "--if-installed"])
            self.assertIn("runtest browser check omitted", output.getvalue())

    def test_optional_entry_can_omit_missing_client_with_selected_browser(self):
        with patch.object(browser.importlib.util, "find_spec", return_value=None):
            output = StringIO()
            with redirect_stdout(output):
                browser.main([*self.argv, f"--chrome={self.selected}", "--if-installed"])
            self.assertIn("runtest browser check omitted", output.getvalue())


if __name__ == "__main__":
    unittest.main()
