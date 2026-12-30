"""Check the attributed source roots with a dirty and partially staged candidate."""
import subprocess
import unittest
import tempfile
from pathlib import Path
from unittest.mock import patch

import check_compatibility as gate


def test_archives():
    with tempfile.TemporaryDirectory(prefix="fw-compatibility-provenance-") as directory:
        repo = Path(directory)

        def git(*args):
            return subprocess.run(["git", *args], cwd=repo, check=True, capture_output=True,
                                  text=True, timeout=10).stdout.strip()

        git("init", "-q")
        for name in gate.FROZEN:
            path = repo / "docs" / (name + ".schema.json")
            path.parent.mkdir(exist_ok=True)
            path.write_text("{}\n")
        library = repo / "framework.ml"
        library.write_text("let revision = 1\n")
        git("add", ".")
        git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.test", "commit", "-qm", "baseline")
        baseline = git("rev-parse", "HEAD")
        library.write_text("let revision = 2\n")
        git("add", library.name)
        git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.test", "commit", "-qm", "candidate")
        candidate = git("rev-parse", "HEAD")
        case = unittest.TestCase()
        # Never silently compare the candidate with itself or substitute an
        # available revision for a missing, unrelated or abbreviated pin.
        unrelated = git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.test",
                        "commit-tree", "HEAD^{tree}", "-m", "unrelated")
        for bad_pin in (candidate, "a" * 40, baseline[:7], unrelated):
            with patch.object(gate, "ROOT", repo), patch.object(gate, "BASELINE", bad_pin), \
                 patch.object(gate, "installed") as install, case.assertRaises(SystemExit):
                gate.qualify_pair()
            install.assert_not_called()
        git("replace", baseline, candidate)
        library.write_text("let revision = 3\n")
        git("add", library.name)
        library.write_text("let revision = 4\n")
        (repo / "docs" / "cli-output-v1.schema.json").write_text("dirty schema\n")
        (repo / "untracked.ml").write_text("let injected = true\n")

        observed = []

        def inspect_source(_profile, *, source_root, **_):
            assert source_root != repo
            assert not (source_root / "untracked.ml").exists()
            assert (source_root / "docs" / "cli-output-v1.schema.json").read_text() == "{}\n"
            observed.append((source_root / library.name).read_text())

        with patch.object(gate, "ROOT", repo), patch.object(gate, "BASELINE", baseline), \
             patch.object(gate, "installed", inspect_source):
            gate.qualify_pair()
        assert observed == ["let revision = 1\n", "let revision = 2\n"]
        assert git("rev-parse", "HEAD") == candidate
        assert git("show", ":framework.ml") == "let revision = 3"
        assert library.read_text() == "let revision = 4\n"
        assert (repo / "untracked.ml").is_file()


if __name__ == "__main__":
    test_archives()
    print("Both attributed build roots exclude staged, unstaged and untracked candidate changes.")
