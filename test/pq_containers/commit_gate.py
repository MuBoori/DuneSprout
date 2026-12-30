"""Lose one COMMIT acknowledgement between the app and Host A's co-located socket (postgres-02 R3).

Run in the app container: `commit_gate.py LISTEN_DIR BACKEND_SOCKET`. It binds
LISTEN_DIR/.s.PGSQL.55432 (mode 0600), prints `gate-ready`, accepts one client and
forwards its bytes opaquely to BACKEND_SOCKET. Server frames are parsed only by
type and bounded length. After an `INSERT 0 1` CommandComplete, the next `COMMIT`
CommandComplete is withheld: the gate prints `gate-held`, waits for `release` on
standard input (the fixture first confirms the row independently on Host A), then
closes the client connection without forwarding the acknowledgement and prints
`gate-dropped`. Nothing is retried and no frame content is printed.
"""
import os
import select
import socket
import struct
import sys
import time


def frame(tag):
    body = tag.encode("ascii") + b"\x00"
    return b"C" + struct.pack("!I", len(body) + 4) + body


INSERTED, COMMITTED = frame("INSERT 0 1"), frame("COMMIT")


def main():
    directory, backend_path = sys.argv[1:]
    endpoint = os.path.join(directory, ".s.PGSQL.55432")
    with socket.socket(socket.AF_UNIX) as listener:
        listener.bind(endpoint)
        os.chmod(endpoint, 0o600)
        listener.listen(1)
        listener.settimeout(20)
        print("gate-ready", flush=True)
        client, _ = listener.accept()
        with client, socket.socket(socket.AF_UNIX) as backend:
            backend.connect(backend_path)
            buffered, inserted, budget = bytearray(), False, 8 << 20
            deadline = time.monotonic() + 30
            while time.monotonic() < deadline and budget > 0:
                readable, _, _ = select.select([client, backend], [], [], 0.2)
                for channel in readable:
                    chunk = channel.recv(16384)
                    if not chunk:
                        print("gate-closed-early", flush=True)
                        return 1
                    budget -= len(chunk)
                    if channel is client:
                        backend.sendall(chunk)
                        continue
                    buffered.extend(chunk)
                    while len(buffered) >= 5:
                        length = struct.unpack_from("!I", buffered, 1)[0]
                        if not 4 <= length <= 65536:
                            print("gate-bad-frame", flush=True)
                            return 1
                        if len(buffered) < 1 + length:
                            break
                        current = bytes(buffered[:1 + length])
                        del buffered[:1 + length]
                        if current == INSERTED:
                            inserted = True
                        if inserted and current == COMMITTED:
                            print("gate-held", flush=True)
                            if sys.stdin.readline().strip() != "release":
                                return 1
                            client.shutdown(socket.SHUT_RDWR)
                            print("gate-dropped", flush=True)
                            return 0
                        client.sendall(current)
            print("gate-timeout", flush=True)
            return 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    finally:
        for name in sys.argv[1:2]:
            try:
                os.unlink(os.path.join(name, ".s.PGSQL.55432"))
            except OSError:
                pass
