"""Interrupt an owned, credential-free native fixture at the about:blank page."""
from contextlib import ExitStack
import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import time
from unittest.mock import patch

import test_account_browser as native
import test_account_wire as wire
import with_postgres

HERE = Path(__file__).resolve()


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def listening(port):
    with socket.socket() as sock:
        sock.settimeout(0.3)
        return sock.connect_ex(("127.0.0.1", port)) == 0


def actor(mode, record, cli, binary):
    signal.signal(signal.SIGTERM, native.unwind_on_termination)
    pids = []
    launch = subprocess.Popen

    def observe_launch(*args, **kwargs):
        process = launch(*args, **kwargs)
        pids.append(process.pid)
        return process

    with ExitStack() as resources:
        # Use the maintained native owners. The two listeners serve health
        # only in this control and the browser never leaves about:blank.
        with patch.object(subprocess, "Popen", observe_launch):
            ports = [resources.enter_context(wire.server("--port=0", env=wire.environment("test"), exe=cli))
                     for _ in range(2)]
            browser = resources.enter_context(native.chrome(binary))
        assert len(pids) == 3 and all(wire.request(port, "GET", "/health")[0] == 200 for port in ports)
        root = Path(os.environ["FRAMEWORK_TEST_TREE_ROOT"])
        profile, = root.glob("fw-account-chrome-*/profile")
        debug = int((profile / "DevToolsActivePort").read_text().splitlines()[0])
        assert browser.script("location.href") == "about:blank"
        if mode == "timeout":
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
        if mode == "close-failure":
            def fail_close(**_kwargs):
                raise OSError("injected disposable websocket close failure")
            browser.ws.close = fail_close
        staged = record.with_suffix(".tmp")
        staged.write_text(json.dumps(dict(runner=os.getpid(), pids=pids, ports=[*ports, debug],
                                         profile=str(profile), root=str(root))))
        staged.replace(record)
        while True:
            signal.pause()


def observe(mode, cli, binary, directory, sentinel):
    record = directory / mode
    # Exercise the same outer main and deadline as the Dune entry, using a
    # shorter explicit deadline and grace only in this uninstalled control.
    wrapper = subprocess.Popen([sys.executable, "-B", HERE, "wrap", mode, record, cli, binary])
    try:
        # Cluster creation precedes the actor's independently enforced 12/30s
        # deadline. Give the outer observer room for both startup phases.
        until = time.monotonic() + 75
        while not record.exists() and wrapper.poll() is None and time.monotonic() < until:
            time.sleep(0.025)
        assert record.exists(), "owned fixture missed native readiness"
        ready = json.loads(record.read_text())
        assert all(alive(pid) for pid in ready["pids"])
        assert all(listening(port) for port in ready["ports"])
        assert Path(ready["profile"]).is_dir()
        if mode != "timeout":
            wrapper.send_signal(signal.SIGTERM)
        code = wrapper.wait(timeout=22)
        assert code == (124 if mode == "timeout" else 128 + signal.SIGTERM), f"unexpected wrapper result {code}"
        until = time.monotonic() + 5
        while any(alive(pid) for pid in [ready["runner"], *ready["pids"]]) and time.monotonic() < until:
            time.sleep(0.025)
        assert not any(alive(pid) for pid in [ready["runner"], *ready["pids"]]), "fixture process survived"
        assert not any(listening(port) for port in ready["ports"]), "fixture port survived"
        assert not Path(ready["profile"]).exists() and not Path(ready["root"]).exists()
        assert record.with_suffix(".unwound").exists() == (mode != "timeout")
        assert sentinel.poll() is None, "unrelated sentinel was signalled"
        print(f"{mode}: runner status={code}; both listeners, browser, ports, profile and cluster gone; sentinel alive",
              flush=True)
    finally:
        if wrapper.poll() is None:
            wrapper.terminate()
            wrapper.wait(timeout=24)


def main():
    if sys.argv[1] in ("wrap", "actor"):
        action, mode, record, cli, binary = sys.argv[1:]
        record = Path(record)
        if action == "wrap":
            sys.argv[1:] = ["--owned-tree", sys.executable, "-B", str(HERE), "actor", mode, str(record), cli, binary]
            with_postgres.main(child_timeout=12 if mode == "timeout" else 30, cleanup_grace=3)
        else:
            try:
                actor(mode, record, cli, binary)
            except OSError as error:
                if mode != "close-failure" or error.args != ("injected disposable websocket close failure",):
                    raise
                print("injected websocket close error reached the runner after cleanup", flush=True)
                raise SystemExit(1) from None
            finally:
                if record.exists():
                    ready = json.loads(record.read_text())
                    assert not any(alive(pid) for pid in ready["pids"]), "inner owners failed to reap children"
                    assert not Path(ready["profile"]).exists(), "inner owner failed to remove profile"
                    record.with_suffix(".unwound").touch()
        return
    cli, selected = sys.argv[1:]
    binary = native.browser_binary(selected)
    if binary is None:
        raise SystemExit("Native cleanup control needs the selected Chrome/Chromium binary")
    with tempfile.TemporaryDirectory() as root:
        sentinel = subprocess.Popen(["/bin/sleep", "120"])
        try:
            for mode in ("interrupt", "close-failure", "timeout"):
                observe(mode, str(Path(cli).resolve()), binary, Path(root), sentinel)
        finally:
            sentinel.terminate()
            sentinel.wait(timeout=5)


if __name__ == "__main__":
    main()
