"""One-request response-loss fixture for with_postgres.py's private disposable server."""
from contextlib import contextmanager
from pathlib import Path
import os
import select
import socket
import struct
import threading
import time

from test_account_catalog import require_owned_environment


class Gate:
    def __init__(self, commit_number=1, *, response="COMMIT", forward_confirmation=False):
        self.armed = threading.Event()
        self.confirmed = threading.Event()
        self.release = threading.Event()
        self.errors = []
        self.commit_number = commit_number
        command = response.encode("ascii") + b"\x00"
        self.response_frame = b"C" + struct.pack("!I", len(command) + 4) + command
        self.commits_seen = 0
        self.forward_confirmation = forward_confirmation
        self.selected = 0
        self.selection_lock = threading.Lock()

    def serve(self, listener, backend_path):
        # Frontend bytes pass opaquely to the owned server. Inspect only bounded
        # server frame lengths and a fixed CommandComplete/ReadyForQuery discriminator.
        deadline = time.monotonic() + 15
        try:
            with listener.accept()[0] as client, socket.socket(socket.AF_UNIX) as backend:
                client.settimeout(3)
                backend.settimeout(3)
                backend.connect(str(backend_path))
                buffered = bytearray()
                held = False
                confirmation = bytearray()
                budget = 8 * 1024 * 1024
                while time.monotonic() < deadline and budget > 0:
                    readable, _, _ = select.select([client, backend], [], [], 0.2)
                    for channel in readable:
                        chunk = channel.recv(16384)
                        if not chunk:
                            return
                        budget -= len(chunk)
                        if channel is client:
                            backend.sendall(chunk)
                            continue
                        buffered.extend(chunk)
                        while len(buffered) >= 5:
                            length = struct.unpack_from("!I", buffered, 1)[0]
                            if not 4 <= length <= 65536:
                                raise ValueError("unexpected owned reply size")
                            if len(buffered) < 1 + length:
                                break
                            frame = bytes(buffered[:1+length])
                            del buffered[:1+length]
                            if self.armed.is_set() and frame == self.response_frame:
                                with self.selection_lock:
                                    self.commits_seen += 1
                                    if self.commits_seen == self.commit_number:
                                        self.selected = 1
                                        held = True
                            if held:
                                if self.forward_confirmation:
                                    confirmation.extend(frame)
                                if frame == b"Z\x00\x00\x00\x05I":
                                    self.confirmed.set()
                                    if not self.release.wait(timeout=4):
                                        raise TimeoutError("missing independent observation")
                                    if not self.forward_confirmation:
                                        return
                                    client.sendall(confirmation)
                                    confirmation.clear()
                                    held = False
                            else:
                                client.sendall(frame)
                raise TimeoutError("owned reply gate budget exceeded")
        except (OSError, ValueError, TimeoutError) as error:
            self.errors.append(type(error).__name__)


@contextmanager
def owned_gate(*, connections=1, commit_number=1, response="COMMIT", forward_confirmation=False):
    if response not in ("COMMIT", "CREATE INDEX"):
        raise ValueError("unsupported owned fixture acknowledgement")
    if connections not in (1, 2):
        raise ValueError("an owned gate takes one or two fixture connections")
    if commit_number not in (1, 2):
        raise ValueError("unsupported owned fixture acknowledgement ordinal")
    require_owned_environment()
    source = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
    directory = source.parent / "ack"
    directory.mkdir(mode=0o700)
    socket_name = ".s.PGSQL.5432"
    endpoint = directory / socket_name
    gate = Gate(commit_number, response=response, forward_confirmation=forward_confirmation)
    try:
        with socket.socket(socket.AF_UNIX) as listener:
            listener.bind(str(endpoint))
            endpoint.chmod(0o700)
            listener.listen(connections)
            listener.settimeout(5)
            threads = [threading.Thread(target=gate.serve, args=(listener, source/socket_name), daemon=True)
                       for _ in range(connections)]
            for thread in threads:
                thread.start()
            try:
                yield gate
            finally:
                gate.release.set()
                for thread in threads:
                    thread.join(timeout=6)
                    if thread.is_alive():
                        raise TimeoutError("owned gate still active")
    finally:
        endpoint.unlink(missing_ok=True)
        directory.rmdir()


def verify_sources():
    directory = Path(__file__).resolve().parent
    observed = directory / "account_observed"
    service = directory.parent / "lib/auth/service"
    for name in ("account_service.ml", "account_service.mli", "session_repository.ml", "account_input.ml"):
        prefix = (observed/"service_prefix.inc").read_bytes() if name == "account_service.ml" else b""
        assert (observed/name).read_bytes() == prefix + (service/name).read_bytes()
