"""A killed call side can leave its self-check alive after the side is reaped."""
from contextlib import ExitStack
from pathlib import Path
import select
import signal
import subprocess
import tempfile

import contract


def start(stack, work):
    helper = work / "fw-outbound-helper-test" / "helper"
    helper.parent.mkdir(parents=True)
    helper.write_text("#!/bin/sh\necho ready\nread line\n")
    helper.chmod(0o700)
    child = stack.enter_context(subprocess.Popen([helper, "--self-check"], stdin=subprocess.PIPE, stdout=subprocess.PIPE))
    stack.callback(child.kill)
    assert select.select([child.stdout], [], [], 5)[0]
    assert child.stdout.readline() == b"ready\n"
    return child


with tempfile.TemporaryDirectory(prefix="fw-orphan-") as root, ExitStack() as stack:
    work = Path(root).resolve() / "work"
    other = start(stack, work.with_name("other"))
    child = start(stack, work)
    contract.emptied(work)
    assert child.wait(timeout=2) == -signal.SIGKILL
    assert not list(work.iterdir())
    assert other.poll() is None
