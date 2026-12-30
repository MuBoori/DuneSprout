"""Check real signal delivery and switch cleanup of the fixture-owned POSIX child."""
import json
import os
from pathlib import Path
import select
import signal
import subprocess
import sys
import time


COMMAND = "fixture:lifecycle"


def gone(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    return False


def owns_group(child, pid):
    try:
        return os.getpgid(pid) == child.pid
    except ProcessLookupError:
        return False


def interrupt(exe, env, action, control, status, code, cleanup):
    pid = None
    with subprocess.Popen([exe, COMMAND, "--action", action, "--json"], env=env,
                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          start_new_session=True, bufsize=0) as child:
        try:
            assert select.select([child.stderr], [], [], 8)[0], "no child readiness barrier"
            ready = child.stderr.readline()
            assert ready.startswith(b"ready "), "fixture child did not become ready"
            pid = int(ready.split()[1])
            assert owns_group(child, pid) and not gone(pid)
            started = time.monotonic()
            child.send_signal(control)
            out, err = child.communicate(timeout=8)
            elapsed = time.monotonic() - started
            assert child.returncode == status, (action, control, child.returncode, len(out), len(err))
            assert b"PRIVATE-" not in out + err
            assert err == cleanup, (action, len(err))
            assert json.loads(out)["error"]["code"] == code
            assert gone(pid), "fixture child PID survived its console scope"
            if action == "force":
                assert elapsed >= 0.15, "forced cancellation preceded the grace interval"
        finally:
            if child.poll() is None or (pid is not None and owns_group(child, pid)):
                try:
                    os.killpg(child.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            child.communicate(timeout=2)


def qualify(exe, companion, env=None):
    env = dict(os.environ if env is None else env, FRAMEWORK_CONSOLE_FIXTURE_CHILD=str(companion))

    def invoke(*args):
        result = subprocess.run([exe, *args], env=env, stdin=subprocess.DEVNULL,
                                capture_output=True, timeout=8)
        return result.returncode, result.stdout, result.stderr

    code, out, err = invoke(COMMAND, "--help=plain")
    assert code == 0 and b"--action" in out and not err
    assert invoke("--version") == (0, b"0.1.0\n", b"")
    code, out, err = invoke(COMMAND, "--action", "invalid")
    assert code == 124 and not out and b"console release" not in err
    assert invoke(COMMAND, "--action", "normal") == (0, b"done\n", b"console release\n")
    code, out, err = invoke(COMMAND, "--action", "child-failure", "--json")
    assert code == 5 and b"PRIVATE-" not in out + err
    assert err == b"runner release\nconsole release\n"
    assert json.loads(out)["error"]["code"] == "lifecycle_failed"
    for control, status in ((signal.SIGINT, 130), (signal.SIGTERM, 143)):
        interrupt(exe, env, "graceful", control, status, "interrupted",
                  b"graceful\nrunner release\nconsole release\n")
        interrupt(exe, env, "force", control, status, "interrupted",
                  b"cancelled\nrunner release\nconsole release\n")
    interrupt(exe, env, "cleanup-failure", signal.SIGTERM, 5, "lifecycle_failed",
              b"runner release\nconsole release\n")


if __name__ == "__main__":
    qualify(*(Path(arg).resolve() for arg in sys.argv[1:]))
    print("Real SIGINT/SIGTERM, completion/grace cancellation and fixture-owned child reap verified")
