"""Check the actual generated application's typed command and its process streams."""
import json
from pathlib import Path
import subprocess
import sys

TRACE = "acquire outer\nacquire inner\nhandle\nrelease inner\nrelease outer\n"


def run_process(exe, args, data, **kwargs):
    if data is None:
        # Keep the input pipe open and empty until the child exits.
        with subprocess.Popen([exe, *args], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, **kwargs) as child:
            try:
                child.wait(timeout=8)
                return child.returncode, child.stdout.read().decode(), child.stderr.read().decode()
            finally:
                if child.poll() is None:
                    child.kill()
    result = subprocess.run([exe, *args], input=data, capture_output=True, timeout=8, **kwargs)
    return result.returncode, result.stdout.decode(), result.stderr.decode()


def invoke(exe, args, data=b""):
    return run_process(exe, args, data)


def qualify(exe, invoke=invoke):
    code, out, err = invoke(exe, ["fixture:console", "--help=plain"], None)
    assert code == 0 and "--count" in out and not err
    code, out, err = invoke(exe, ["--version"], None)
    assert code == 0 and out.strip() == "0.1.0" and not err
    for args in ([], ["--count", "6"], ["--unknown"]):
        code, out, err = invoke(exe, ["fixture:console", *args], None)
        assert code == 124 and not out and err and "acquire" not in err
    assert invoke(exe, ["fixture:console", "--count", "2"], None) == (0, "2/0\n", TRACE)
    assert invoke(exe, ["fixture:console", "--count", "2", "--read"], b"four") == (0, "2/4\n", TRACE)
    code, out, err = invoke(exe, ["fixture:console", "--count", "1", "--fail", "--json"])
    assert (code, err) == (6, TRACE)
    assert json.loads(out) == {"schema_version": 1, "operation": "fixture:console", "ok": False,
                              "error": {"code": "fixture_refused", "message": "Fixture refused"}}
    code, out, err = invoke(exe, ["fixture:console", "--count", "2", "--read", "--json"], b"too long")
    assert (code, err) == (2, "")  # Input is admitted before hooks.
    assert json.loads(out)["error"]["code"] == "input_too_large"
    for stage in ("handler", "release"):
        code, out, err = invoke(exe, ["fixture:console", "--count", "1", "--throw", stage, "--json"])
        assert "PRIVATE-" not in out + err
        assert (code, err) == (5, TRACE)
        assert json.loads(out)["error"] == {"code": "command_failed", "message": "Command failed"}


if __name__ == "__main__":
    qualify(Path(sys.argv[1]).resolve())
