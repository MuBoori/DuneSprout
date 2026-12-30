"""A peer of the outbound tests that does not come up is killed and reaped, and the test fails with a clear message."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
from types import SimpleNamespace

import fixture

LIMIT = 2
assert fixture.READY_SECONDS == 20


class Popen(subprocess.Popen):
    """Keeps the last peer, so that nothing depends on how soon it starts."""
    last = None

    def __init__(self, *arguments, **options):
        super().__init__(*arguments, **options)
        Popen.last = self


subprocess.Popen = Popen

with tempfile.TemporaryDirectory(prefix="fw-outbound-fixture-") as directory:
    work = Path(directory)
    silent, talking, prompt = (work / name for name in ("silent", "talking", "prompt"))
    silent.write_text("#!/bin/sh\nexec /bin/sleep 60\n")
    # It says something, but never what the test waits for.
    talking.write_text("#!/bin/sh\nwhile :; do echo Using default parameters; /bin/sleep 0.1; done\n")
    prompt.write_text("#!/bin/sh\necho READY 7\nexec /bin/sleep 60\n")
    for program in (silent, talking, prompt):
        program.chmod(0o700)
    pki = SimpleNamespace(openssl=silent, work=work, env={"PATH": os.defpath})
    loud = SimpleNamespace(openssl=talking, work=work, env={"PATH": os.defpath})

    def crafted():
        python, sys.executable = sys.executable, str(silent)
        try:
            entered(fixture.crafted_peer("any"))
        finally:
            sys.executable = python

    def entered(context):
        with context:
            pass

    # A peer that is ready is not killed later: its timer has ended.
    with fixture.server(prompt, work) as (child, port):
        timers = [thread for thread in threading.enumerate() if isinstance(thread, threading.Timer)]
        for timer in timers:
            timer.join(5)
        assert not any(timer.is_alive() for timer in timers), "the timer of a peer that is ready goes on"
        assert port == 7 and child.poll() is None

    fixture.READY_SECONDS = LIMIT
    for name, start in (("silent", lambda: entered(fixture.server(silent, work))),
                        ("s_server", lambda: entered(fixture.s_server(pki, work, 1))),
                        ("s_server", lambda: entered(fixture.s_server(loud, work, 1))), ("crafted_peer.py any", crafted)):
        began, said, Popen.last = time.monotonic(), None, None
        watch = threading.Timer(30, lambda: Popen.last.kill())  # without a limit in the fixture
        watch.start()
        try:
            start()
        except AssertionError as error:
            said = str(error)
        watch.cancel()
        took = time.monotonic() - began
        assert said == f"{name} was not ready after {LIMIT} s", said
        assert LIMIT <= took < 25, took
        assert Popen.last.returncode == -9, ("the peer was not killed and reaped", Popen.last.returncode)
print("A peer that is not ready in time is killed and reaped; one that is ready is left alone.")
