"""The worker source and candidate runner must both come from pinned archives."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import check_routing_upgrade as gate


class WorkerSources(unittest.TestCase):
    def test_public_import(self):
        with tempfile.TemporaryDirectory(prefix="queue-sources-") as directory:
            repo = Path(directory)

            def git(*args):
                return subprocess.check_output(
                    ["git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.test", *args],
                    cwd=repo, text=True, timeout=10).strip()

            git("init", "-q")
            for name, (_, _, probe) in gate.UPGRADES.items():
                path = repo / probe
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(name)
            git("add", ".")
            git("commit", "-qm", "baseline")
            pin = git("rev-parse", "HEAD")
            for _, _, probe in gate.UPGRADES.values():
                (repo / probe).write_text("candidate")
            runner = repo / "test/queue/check_installed.py"
            runner.parent.mkdir()
            runner.write_text("""from pathlib import Path
import os
assert Path.cwd() == Path(__file__).resolve().parents[2]
for key, expected in {bindings!r}.items():
    assert Path(os.environ[key]).read_text() == expected
""".format(bindings={variable: name for name, (_, variable, _) in gate.UPGRADES.items()}))
            git("add", ".")
            git("commit", "-qm", "candidate")
            runner.write_text("raise SystemExit('dirty tree was executed')")
            for key in gate.UPGRADES:
                (repo / gate.UPGRADES[key][2]).write_text("uncommitted")

            def worker(app, stage, installed, probe):
                self.assertEqual(installed["OCAMLPATH"], str(stage / "lib"))
                self.assertEqual(probe.read_text(), app.name)
                return probe

            with patch.object(gate, "ROOT", repo), patch.object(gate, "PUBLIC_BASELINE", pin), \
                 patch.object(gate, "install_baseline") as install, \
                 patch.object(gate, "frozen_worker", worker), \
                 patch.dict(os.environ, {"QUEUE_ROUTE_FROZEN_PROBE": "untrusted"}), \
                 patch.object(sys, "argv", ["check_routing_upgrade.py"]):
                gate.main()
                install.assert_called_once()
                sys.argv.append("--historical")
                with self.assertRaisesRegex(SystemExit, "Missing or unrelated baseline"):
                    gate.main()
                install.assert_called_once()


if __name__ == "__main__":
    unittest.main()
