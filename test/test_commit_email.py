"""Exercise the privacy checks with disposable repositories and synthetic data."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

CHECK = Path(__file__).resolve().parents[1] / "scripts/ci/commit_email.py"
AUTHOR = "100+contributor@users.noreply.github.com"
COMMITTER = "maintainer@users.noreply.github.com"
PRIVATE = "private@example.test"


class CommitEmailTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.run_command("git", "init", "-q", "-b", "main")
        self.run_command("git", "init", "-q", "--bare", "remote.git")
        self.commit()
        self.check("install")

    def run_command(self, *command, author=AUTHOR, committer=COMMITTER, reject=False):
        env = dict(PATH=os.environ["PATH"], HOME=str(self.root), GIT_CONFIG_NOSYSTEM="1",
                   GIT_AUTHOR_NAME="Contributor", GIT_AUTHOR_EMAIL=author,
                   GIT_COMMITTER_NAME="Maintainer", GIT_COMMITTER_EMAIL=committer)
        result = subprocess.run(command, cwd=self.root, env=env, text=True,
                                capture_output=True)
        output = result.stdout + result.stderr
        self.assertNotIn(PRIVATE, output)
        self.assertEqual(result.returncode == 0, not reject, output)
        if reject:
            self.assertIn("no-reply", output)
        return result.stdout.strip()

    def check(self, *args, **kwargs):
        return self.run_command(sys.executable, CHECK, *args, **kwargs)

    def commit(self, *args, **kwargs):
        self.run_command("git", "commit", "--allow-empty", "-qm", "example", *args, **kwargs)

    def test_valid_identities_and_merge(self):
        self.check("install")
        self.run_command("git", "switch", "-qc", "topic")
        self.commit(author="1+automation[bot]@users.noreply.github.com")
        self.run_command("git", "switch", "-q", "main")
        self.run_command("git", "merge", "--no-ff", "--no-edit", "topic",
                         committer="noreply@github.com")
        self.check("check", "HEAD")
        self.run_command("git", "push", "remote.git", "main")

    def test_rejects_both_roles_and_spoofed_suffix(self):
        self.commit("--no-verify", author=PRIVATE, reject=True)
        self.commit(committer=PRIVATE, reject=True)
        self.commit(author=AUTHOR + ".example.test", reject=True)
        self.commit("--author=Other <" + PRIVATE + ">", reject=True)

    def test_unchecked_side_branch_cannot_hide_behind_a_clean_merge(self):
        bad = self.run_command("git", "commit-tree", "HEAD^{tree}", "-p", "HEAD",
                               "-m", "unchecked", committer=PRIVATE)
        self.run_command("git", "merge", "--no-ff", "--no-edit", bad)
        (self.root / ".mailmap").write_text(f"<{COMMITTER}> <{PRIVATE}>\n")
        self.check("check", "HEAD", reject=True)
        self.run_command("git", "push", "remote.git", "main", reject=True)
        self.assertEqual(self.run_command("git", "ls-remote", "remote.git"), "")

    def test_bad_author_and_coauthor(self):
        for email, message in [(PRIVATE, "unchecked"),
                               (AUTHOR, f"subject\n\nCo-authored-by: Other <{PRIVATE}>")]:
            bad = self.run_command("git", "commit-tree", "HEAD^{tree}", "-m", message,
                                   author=email)
            self.check("check", bad, reject=True)

    def test_existing_hook_is_preserved(self):
        hook = self.root / ".git/hooks/pre-push"
        hook.write_text("custom hook")
        self.check("install", reject=True)
        self.assertEqual(hook.read_text(), "custom hook")


if __name__ == "__main__":
    unittest.main()
