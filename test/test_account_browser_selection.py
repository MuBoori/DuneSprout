"""Exercise native fixture selection without starting a browser or database."""

from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import test_account_browser as browser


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
