"""Bounded observation of status from the owned PQ startup probes."""

from contextlib import contextmanager
import os
import re
import selectors
import signal
import stat
import subprocess
import time


# The installed bytecode probe hashes the static helper before its native timer
# starts. These test-only limits cover scheduling around that preparation.
COPY_STALL = 6.0
BYTECODE_STARTUP_CEILING = 24.0
POST_VERIFICATION = 8.0
OBSERVE_INTERVAL = 0.05
STATUS_LIMIT = 96


@contextmanager
def owned_probe(arguments, *, env, stdin, isolate=True):
    child = subprocess.Popen(arguments, env=env, stdin=stdin, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, start_new_session=isolate, bufsize=0)
    try:
        yield child
    finally:
        try:
            if child.returncode is None:
                # Signal the owned group before wait can release the leader's PID.
                # A PostgreSQL owned-tree caller can supply its enclosing group.
                try:
                    if isolate:
                        os.killpg(child.pid, signal.SIGKILL)
                    else:
                        child.kill()
                except ProcessLookupError:
                    pass
                except PermissionError:
                    # Darwin may return EPERM for an unreaped exited group leader.
                    exited = os.waitid(os.P_PID, child.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT)
                    if exited is None:
                        raise AssertionError("cannot stop the owned startup probe") from None
                try:
                    child.wait(timeout=4)
                except subprocess.TimeoutExpired:
                    raise AssertionError("owned startup probe did not exit after cleanup") from None
        finally:
            for stream in (child.stdin, child.stdout, child.stderr):
                if stream is not None:
                    stream.close()


class Startup:
    def __init__(self, child, label, *, timeout, snapshot=None):
        self.child = child
        self.label = label
        self.snapshot = snapshot
        self.began = time.monotonic()
        self.ceiling = self.began + (BYTECODE_STARTUP_CEILING if snapshot else timeout)
        self.progress = self.began
        self.verified = None
        self.copied = 0
        self.phase = "waiting for snapshot" if snapshot else "waiting for startup result"
        self.streams = selectors.DefaultSelector()
        self.streams.register(child.stdout, selectors.EVENT_READ)
        self.streams.register(child.stderr, selectors.EVENT_READ)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.streams.close()

    def fail(self, reason):
        elapsed = time.monotonic() - self.began
        copied = f", {self.copied} snapshot bytes observed" if self.snapshot else ""
        raise AssertionError(f"{self.label}: {reason} during {self.phase} ({elapsed:.2f}s{copied})")

    def remaining(self):
        now = time.monotonic()
        deadline = self.ceiling
        if self.snapshot:
            if self.verified is None:
                directory, size = self.snapshot
                for helper in directory.glob("fw-pq-http-*/helper"):
                    try:
                        observed = helper.lstat()
                    except FileNotFoundError:
                        continue
                    except OSError:
                        self.fail("cannot inspect staged helper")
                    if not stat.S_ISREG(observed.st_mode) or observed.st_size > size:
                        self.fail("unexpected staged helper")
                    self.phase = "copying and verifying snapshot"
                    if observed.st_size > self.copied:
                        self.copied = observed.st_size
                        self.progress = now
                    if observed.st_mode & stat.S_IXUSR:
                        if observed.st_size != size:
                            self.fail("incomplete executable snapshot")
                        self.verified = now
                        self.phase = "waiting for native startup result"
            if self.verified is None:
                deadline = min(deadline, self.progress + COPY_STALL)
            else:
                deadline = min(deadline, self.verified + POST_VERIFICATION)
        remaining = deadline - now
        if remaining <= 0:
            self.fail("startup deadline expired")
        return remaining

    def next_byte(self):
        while self.streams.get_map():
            remaining = self.remaining()
            pause = min(remaining, OBSERVE_INTERVAL) if self.snapshot else remaining
            for key, _ in self.streams.select(pause):
                byte = os.read(key.fd, 1)
                if not byte:
                    self.streams.unregister(key.fileobj)
                elif key.fileobj is self.child.stderr:
                    self.fail("unexpected startup stderr")
                else:
                    return byte
        return b""

    def line(self, *, refuse_ready=False):
        outcome = bytearray()
        for _ in range(STATUS_LIMIT):
            byte = self.next_byte()
            if not byte:
                self.fail("probe closed before reporting expected status")
            outcome += byte
            if refuse_ready and outcome == b"READY ":
                self.fail("unexpected READY before refusal")
            if byte == b"\n":
                return bytes(outcome[:-1])
        self.fail("startup status exceeds limit")

    def port(self):
        ready = re.fullmatch(rb"READY ([1-9][0-9]{0,4})", self.line())
        if ready is None or not (1 <= int(ready[1]) <= 65535):
            self.fail("invalid readiness status")
        return int(ready[1])

    def refusal(self, expected):
        if self.line(refuse_ready=True) != b"TYPED_HANDLER 0":
            self.fail("probe did not report zero handlers")
        if self.line(refuse_ready=True) != expected.encode("ascii"):
            self.fail(f"probe did not report {expected}")
        if self.next_byte():
            self.fail("additional refusal output")
        # Once both pipes close, the expected refusal protocol is complete.
        try:
            exit_code = self.child.wait(timeout=self.remaining())
        except subprocess.TimeoutExpired:
            self.fail("probe did not exit after refusal")
        if exit_code != 1:
            self.fail("probe refused with unexpected exit status")
