"""Drive the prompt process through real PTYs and open pipes, with separate JSON stdout."""
from contextlib import contextmanager
import errno
import fcntl
import json
import os
from pathlib import Path
import pty
import select
import signal
import subprocess
import sys
import termios
import time


COMMAND = "fixture:prompt"
QUESTION = b"Proceed with preview? [yes/no]"
MENU = b"Select a preview\r\n1. Summary\r\n2. Details\r\nSelection number:"
PROGRESS = b"Preparing preview [0/2]\nPreparing preview [2/2]\n"


@contextmanager
def tty():
    master, slave = pty.openpty()
    try:
        # Only the test driver is nonblocking. Preserve the child's tty.
        os.set_blocking(master, False)
        yield master, slave
    finally:
        os.close(master)
        os.close(slave)


class Session:
    def __init__(self, proc, master):
        self.proc = proc
        self.master = master
        self.transcript = b""

    def answer(self, value):
        assert os.write(self.master, value) == len(value)

    def read(self):
        try:
            return os.read(self.master, 2048)
        except BlockingIOError:
            return None
        except OSError as exc:
            if exc.errno != errno.EIO:
                raise
            return b""

    def expect(self, marker):
        deadline = time.monotonic() + 5
        while marker not in self.transcript:
            assert len(self.transcript) <= 8192, "oversized terminal transcript"
            remaining = deadline - time.monotonic()
            assert remaining > 0 and select.select([self.master], [], [], remaining)[0], "no terminal prompt"
            output = self.read()
            if output is None:
                continue
            assert output, "terminal closed while waiting for prompt"
            self.transcript += output

    def drain_terminal(self):
        while chunk := self.read():
            self.transcript += chunk
            assert len(self.transcript) <= 8192, "oversized terminal transcript"

    def finish(self, code, error=None):
        # communicate() only drains the stdout pipe. Service the independent
        # terminal too, including during the child's final flush and exit.
        deadline = time.monotonic() + 6
        while self.proc.poll() is None:
            remaining = deadline - time.monotonic()
            assert remaining > 0, "prompt process did not exit"
            if select.select([self.master], [], [], min(remaining, 0.025))[0]:
                self.drain_terminal()
        self.drain_terminal()
        out, _ = self.proc.communicate(timeout=max(0, deadline - time.monotonic()))
        assert self.proc.returncode == code, (self.proc.returncode, len(out))
        assert len(out.splitlines()) == 1
        result = json.loads(out)
        assert result["schema_version"] == 1 and result["operation"] == COMMAND
        if error:
            assert not result["ok"] and result["error"]["code"] == error
        else:
            assert result["ok"]
        return result


def session(exe, env, *args):
    return terminal_child([exe, COMMAND, *args, "--json"], env)


@contextmanager
def terminal_child(argv, env):
    # Popen.__exit__ waits without a deadline. On failure close both PTY
    # ends before reaping, so a blocked terminal close cannot stall cleanup.
    proc = None
    try:
        with tty() as (master, slave):
            flags = fcntl.fcntl(slave, fcntl.F_GETFL)
            attributes = termios.tcgetattr(slave)
            # Isolate signals without making the child a session leader.
            # Otherwise reopening stdin can acquire the PTY as its controlling
            # terminal and Darwin revokes the parent's slave on child exit.
            proc = subprocess.Popen(argv, env=env, stdin=slave, stderr=slave,
                                    stdout=subprocess.PIPE, process_group=0)
            yield Session(proc, master)
            assert fcntl.fcntl(slave, fcntl.F_GETFL) & os.O_NONBLOCK == flags & os.O_NONBLOCK
            assert termios.tcgetattr(slave) == attributes
    finally:
        if proc is not None:
            if proc.poll() is None:
                proc.kill()
            proc.stdout.close()
            proc.wait(timeout=3)


def pipe_open(exe, env, flags, stdin=subprocess.PIPE, stderr=subprocess.PIPE):
    with subprocess.Popen([exe, COMMAND, *flags, "--json"], env=env, stdin=stdin,
                          stdout=subprocess.PIPE, stderr=stderr) as child:
        try:
            child.wait(timeout=5)  # Keep stdin open and empty while the command exits.
            out, err = child.communicate(timeout=3)
            return child.returncode, out, err or b""
        finally:
            if child.poll() is None:
                child.kill()


def check_stale_readiness():
    # A readable indication is not a reservation of the bytes. Consume
    # the indicated byte before Session gets to read from the same PTY.
    with tty() as (master, slave):
        assert os.write(slave, b"x") == 1
        assert select.select([master], [], [], 2)[0]
        assert os.read(master, 1) == b"x"
        assert not os.get_blocking(master), "a stale PTY indication can block past the deadline"
        assert Session(None, master).read() is None


def check_prompt_drain():
    # A PTY can fill before our transcript limit. The child must be able
    # to finish its last terminal write before it closes JSON stdout.
    result = json.dumps(dict(schema_version=1, operation=COMMAND, ok=True))
    script = """
import os, sys
os.close(os.open(os.ttyname(0), os.O_RDONLY))
assert os.getpgrp() == os.getpid() and os.getsid(0) != os.getpid()
sys.stderr.write("x" * 8192)
sys.stderr.flush()
print(sys.argv[1])
"""
    with terminal_child([sys.executable, "-I", "-S", "-c", script, result], None) as active:
        active.finish(0)
        assert active.transcript == b"x" * 8192


def qualify(exe, env=None):
    env = dict(os.environ if env is None else env)
    for flag in ([], ["--no-interaction"]):
        code, out, err = pipe_open(exe, env, flag)
        assert code == 2 and not err and json.loads(out)["error"]["code"] == "interaction_disabled"
    code, out, err = pipe_open(exe, env, ["--interactive"])
    assert code == 2 and not err and json.loads(out)["error"]["code"] == "terminal_unavailable"
    code, out, err = pipe_open(exe, env, ["--no-interaction", "--progress-only"])
    assert code == 0 and json.loads(out)["data"]["selected"] == "summary" and err == PROGRESS
    code, out, err = pipe_open(exe, env, ["--interactive", "--no-interaction"])
    assert code == 124 and not out and b"Choose one interaction mode" in err
    with tty() as (_, first), tty() as (_, second):
        code, out, _ = pipe_open(exe, env, ["--interactive"], stdin=first, stderr=second)
        assert code == 2 and json.loads(out)["error"]["code"] == "terminal_unavailable"
    with session(exe, env, "--interactive") as active:
        active.expect(QUESTION)
        active.answer(b"yes\n")
        active.expect(MENU)
        active.answer(b"2\n")
        result = active.finish(0)
        assert result["data"] == {"selected":"details"}
        assert b"Preparing preview [0/2]" in active.transcript
        assert b"Preparing preview [2/2]" in active.transcript
    for answer, error in ((b"no\n", "declined"), (b"PRIVATE\n", "invalid_answer"),
                          (b"x" * 65 + b"\nyes\n", "prompt_limit"), (b"\x04", "end_of_input")):
        with session(exe, env, "--interactive") as active:
            active.expect(QUESTION)
            active.answer(answer)
            active.finish(2, error)
            assert active.transcript.count(QUESTION) == 1 and MENU not in active.transcript
    with session(exe, env, "--interactive") as active:
        active.expect(QUESTION)
        active.answer(b"yes\n")
        active.expect(MENU)
        active.answer(b"01\n")
        active.finish(2, "invalid_answer")
    for signum, status in ((signal.SIGINT, 130), (signal.SIGTERM, 143)):
        with session(exe, env, "--interactive") as active:
            active.expect(QUESTION)
            active.proc.send_signal(signum)
            active.finish(status, "interrupted")
            assert MENU not in active.transcript


if __name__ == "__main__":
    check_stale_readiness()
    check_prompt_drain()
    qualify(Path(sys.argv[1]).resolve())
    print("Typed PTY prompts, signal interruption, pipe refusal, and separate JSON/progress streams verified")
