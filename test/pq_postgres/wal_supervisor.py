"""Bounded supervisor for the uninstalled, owned WAL receiver fixture."""
from contextlib import contextmanager
from dataclasses import dataclass
import os
import select
import socket
import stat
import subprocess
import threading
from time import CLOCK_MONOTONIC, clock_gettime


REFUSED_TCP_EXIT = 5


def monotonic():
    return clock_gettime(CLOCK_MONOTONIC)


@dataclass
class Attempt:
    started: float
    receiver: int | None = None
    finished: float | None = None
    outcome: str | None = None


class Receiver:
    """Identify a unique walreceiver child of one owned standby postmaster."""

    def __init__(self, standby, env):
        info = standby.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o077:
            raise RuntimeError("Owned standby directory refused")
        self.standby = standby
        self.pid_file = standby / "postmaster.pid"
        self.env = env
        self.identity = None

    def postmaster(self):
        try:
            fd = os.open(self.pid_file, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except FileNotFoundError:
            return None
        with os.fdopen(fd, "rb") as source:
            info = os.fstat(source.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_size > 1024:
                raise RuntimeError("Standby postmaster identity refused")
            lines = source.read(1025).splitlines()
        if len(lines) < 3 or not lines[0].isdigit() or not lines[2].isdigit():
            return None
        pid = int(lines[0])
        if lines[1] != os.fsencode(self.standby) or not 2 <= pid <= 2147483647:
            raise RuntimeError("Standby postmaster PID refused")
        return pid, int(lines[2]), info.st_dev, info.st_ino

    def __call__(self):
        identity = self.postmaster()
        if self.identity is not None and identity != self.identity:
            raise RuntimeError("Owned standby postmaster changed")
        if identity is None:
            return None
        self.identity = identity
        result = subprocess.run(["pgrep", "-P", str(identity[0]), "-f", "walreceiver"],
                                env=self.env, capture_output=True, timeout=2)
        candidates = result.stdout.split()
        if self.postmaster() != identity:
            raise RuntimeError("Owned standby postmaster changed")
        if result.returncode == 0 and len(candidates) == 1 and candidates[0].isdigit():
            pid = int(candidates[0])
            if 2 <= pid <= 2147483647:
                return pid
        return None


class Supervisor:
    max_attempts = 5
    lifetime = 90
    first_backoff = 0.20
    max_backoff = 0.80

    def __init__(self, endpoint, relay, identify, env, *, spawn=subprocess.Popen, policy=None):
        self.endpoint = endpoint
        self.relay = relay
        self.identify = identify
        self.spawn = spawn
        self.env = env
        self.policy = policy
        self.stopping = threading.Event()
        self.finished = threading.Event()
        self.lock = threading.Lock()
        self.attempts = []
        self.started = False
        self.outcome = None

    def snapshot(self):
        with self.lock:
            return [(attempt.started, attempt.receiver, attempt.finished, attempt.outcome)
                    for attempt in self.attempts]

    def run_child(self, connection, attempt, deadline):
        receiver = self.identify()
        if receiver is None:
            return "receiver_refused"
        if self.stopping.is_set() or monotonic() >= deadline:
            return "closed"
        if self.policy is not None and not self.policy.admit():
            return "policy_refused"
        if self.stopping.is_set() or monotonic() >= deadline:
            return "closed"
        read_grant, write_grant = os.pipe()
        try:
            proof_in, proof_out = os.pipe() if self.policy is not None else (None, None)
        except OSError:
            os.close(read_grant)
            os.close(write_grant)
            raise
        child = None
        granted = False
        try:
            try:
                os.set_blocking(write_grant, False)
                grant_deadline = str(int(deadline * 1_000_000_000))
                launch = [*self.relay, str(receiver), str(read_grant), grant_deadline]
                descriptors = (read_grant,)
                output = subprocess.DEVNULL
                if proof_in is not None:
                    launch += ["7", str(proof_in)]
                    descriptors += (proof_in,)
                    output = subprocess.PIPE
                child = self.spawn(launch, stdin=connection, pass_fds=descriptors,
                                   stdout=output, stderr=subprocess.DEVNULL, env=self.env)
                connection.close()
                # Process creation may return after shutdown or the deadline.
                # Until this decision, the child lacks its one-shot grant.
                with self.lock:
                    if not self.stopping.is_set() and monotonic() < deadline:
                        try:
                            granted = os.write(write_grant, b"\x01") == 1
                        except BrokenPipeError:
                            pass
                        if granted:
                            attempt.receiver = receiver
            finally:
                os.close(read_grant)
                os.close(write_grant)
                if proof_in is not None:
                    os.close(proof_in)
            if not granted:
                try:
                    child.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    pass
                return "closed" if self.stopping.is_set() or monotonic() >= deadline else "relay_refused"
            if proof_out is not None:
                proof_deadline = min(deadline, monotonic() + 8)
                wire = b""
                while not self.stopping.is_set() and monotonic() < proof_deadline:
                    readable, _, _ = select.select([child.stdout], [], [], 0.1)
                    if readable:
                        wire = os.read(child.stdout.fileno(), 34)
                        break
                if wire:
                    if not self.policy.verify(wire):
                        return "policy_refused"
                    with self.lock:
                        if not self.stopping.is_set() and monotonic() < deadline:
                            try:
                                os.write(proof_out, b"\x01")
                            except BrokenPipeError:
                                return "policy_refused"
                os.close(proof_out)
                proof_out = None
            while child.poll() is None and monotonic() < deadline:
                if self.stopping.wait(0.05):
                    break
            if child.poll() is not None:
                if self.policy is not None and child.returncode == REFUSED_TCP_EXIT:
                    return "transport_refused"
                return "relay_closed" if child.returncode == 0 else "relay_refused"
            return "closed"
        finally:
            if proof_out is not None:
                os.close(proof_out)
            if child is not None and child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait(timeout=2)

    def run(self, listener):
        deadline = monotonic() + self.lifetime
        delay = self.first_backoff
        try:
            while not self.stopping.is_set() and monotonic() < deadline:
                try:
                    connection, _ = listener.accept()
                except TimeoutError:
                    continue
                with connection:
                    attempt = Attempt(monotonic())
                    with self.lock:
                        if self.stopping.is_set() or monotonic() >= deadline:
                            break
                        self.attempts.append(attempt)
                    outcome = "supervisor_refused"
                    try:
                        outcome = self.run_child(connection, attempt, deadline)
                    finally:
                        with self.lock:
                            attempt.finished, attempt.outcome = monotonic(), outcome
                if self.stopping.is_set():
                    self.outcome = "stopped"
                    return
                if self.policy is not None:
                    if outcome != "transport_refused":
                        if outcome != "policy_refused":
                            self.policy.unknown()
                        self.outcome = "policy_stopped"
                        return
                    wait = self.policy.retry_transport()
                    if wait is None:
                        self.outcome = "exhausted"
                        return
                    self.stopping.wait(min(wait, max(0, deadline - monotonic())))
                    continue
                if len(self.attempts) == self.max_attempts:
                    self.outcome = "exhausted"
                    return
                self.stopping.wait(min(delay, max(0, deadline - monotonic())))
                delay = min(2 * delay, self.max_backoff)
            self.outcome = "stopped" if self.stopping.is_set() else "deadline"
        except Exception:
            self.outcome = "failed"
        finally:
            listener.close()
            self.finished.set()

    @contextmanager
    def own(self):
        with self.lock:
            if self.started:
                raise RuntimeError("Supervisor lifetime already used")
            self.started = True
        directory = self.endpoint.parent.lstat()
        if not stat.S_ISDIR(directory.st_mode) or directory.st_uid != os.geteuid() or directory.st_mode & 0o077:
            raise RuntimeError("Supervisor socket directory refused")
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
            listener.bind(str(self.endpoint))
            bound = self.endpoint.lstat()
            try:
                self.endpoint.chmod(0o600)
                listener.listen(1)
                listener.settimeout(0.1)
                worker = threading.Thread(target=self.run, args=(listener,), daemon=True)
                try:
                    worker.start()
                    yield self
                finally:
                    # Close admission against the grant, without waiting for
                    # process creation to return.
                    with self.lock:
                        self.stopping.set()
                    if worker.ident is not None:
                        worker.join(timeout=8)
                    if worker.is_alive() or self.outcome == "failed":
                        raise RuntimeError("Supervisor shutdown failed")
            finally:
                try:
                    current = self.endpoint.lstat()
                except FileNotFoundError:
                    current = None
                if current and (current.st_dev, current.st_ino) == (bound.st_dev, bound.st_ino):
                    self.endpoint.unlink()
