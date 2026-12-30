"""Exercise offline preflight with an empty workspace and disconnected settings."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from discovery_schema import DiscoverySchema


def check(executable, directory, fields, expected, schema):
    result = subprocess.run([executable, "--check-config"], cwd=directory, input=fields,
                            capture_output=True, text=True, timeout=8)
    stream = result.stdout if expected else result.stderr
    assert result.returncode == (0 if expected else 2)
    assert (result.stderr if expected else result.stdout) == ""
    assert stream.count("\n") == 1
    report = json.loads(stream)
    assert schema.accepts(report)
    assert report == {"schema_version": 1, "operation": "check-config", "valid": expected}


def qualify(executable, schema_file):
    schema = DiscoverySchema(json.loads(schema_file.read_text()))
    assert not schema.accepts({"ok": True, "phase": "paused"})
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        rows = ["helper=" + str(directory/"absent-helper"), "database=private_fixture",
                "phase=paused", "fence=0/200"]
        for label in ("primary", "standby"):
            rows += [f"{label}_role=private_{label}", f"{label}_directory={directory}/{label}",
                     f"{label}_bundle={directory}/{label}.bundle", f"{label}_sha384=" + "a"*96,
                     f"{label}_sequence=3", f"{label}_floor=2"]
        body = "\n".join(rows) + "\n"
        for phase in ("paused", "caught_up"):
            check(executable, directory, body.replace("phase=paused", "phase="+phase), True, schema)
        for bad in (body.rstrip("\n"), body + "database=private_fixture\n",
                    body.replace("primary_sequence=3", "primary_sequence=2"),
                    body.replace("private_standby", "private_primary"), "s"*8193):
            check(executable, directory, bad, False, schema)
        fd = os.open(directory, os.O_RDONLY)
        try:
            unreadable = subprocess.run([executable, "--check-config"], stdin=fd, cwd=directory,
                                        text=True, capture_output=True, timeout=8)
        finally:
            os.close(fd)
        assert (unreadable.returncode, unreadable.stdout) == (1, "")
        error = json.loads(unreadable.stderr)
        assert schema.accepts(error)
        assert error == {"schema_version": 1, "operation": "check-config", "error": "input_unavailable"}
        with subprocess.Popen([executable, "--help=plain"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, cwd=directory) as child:
            try:
                assert child.wait(timeout=5) == 0
                assert b"--check-config" in child.stdout.read()
                assert child.stderr.read() == b""
            finally:
                if child.poll() is None:
                    child.kill()
        assert list(directory.iterdir()) == []


if __name__ == "__main__":
    qualify(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())
