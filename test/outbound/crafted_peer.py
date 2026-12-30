"""Test-only TLS peer that answers a ClientHello with a deliberately non-profile
ServerHello, or (stall) with nothing. It then reports every byte the client
sends until it closes, so a test sees that no request was among them."""
import os
import socket
import struct
import sys

MODES = {  # (legacy/supported version, cipher, key-share group, include pre_shared_key)
    "tls12": (b"\x03\x03", b"\x13\x02", None, False),
    "x25519": (b"\x03\x04", b"\x13\x02", b"\x00\x1d", False),
    "aes128": (b"\x03\x04", b"\x13\x01", b"\x02\x01", False),
    "psk": (b"\x03\x04", b"\x13\x02", b"\x02\x01", True),
}
STALL = "stall"


def client_hello(conn):
    header = conn.recv(5, socket.MSG_WAITALL)
    body = conn.recv(struct.unpack(">H", header[3:5])[0], socket.MSG_WAITALL)
    session_length = body[38]
    return body[39:39 + session_length]


def server_hello(mode, session):
    version, cipher, group, psk = MODES[mode]
    extensions = b""
    if version == b"\x03\x04":
        extensions += b"\x00\x2b\x00\x02\x03\x04"
    if group:
        share = os.urandom(32 if group == b"\x00\x1d" else 1088)
        extensions += b"\x00\x33" + struct.pack(">H", 4 + len(share)) + group + struct.pack(">H", len(share)) + share
    if psk:
        extensions += b"\x00\x29\x00\x02\x00\x00"
    body = (b"\x03\x03" + os.urandom(32) + bytes([len(session)]) + session + cipher + b"\x00"
            + struct.pack(">H", len(extensions)) + extensions)
    handshake = b"\x02" + struct.pack(">I", len(body))[1:] + body
    return b"\x16\x03\x03" + struct.pack(">H", len(handshake)) + handshake


def rest(conn):
    """Everything the client sends after the ServerHello, until it closes."""
    received = b""
    while chunk := conn.recv(4096):
        received += chunk
    return received


mode = sys.argv[1]
with socket.socket() as listener:
    listener.bind(("127.0.0.1", 0))
    listener.listen(1)
    print("READY", listener.getsockname()[1], flush=True)
    conn, _ = listener.accept()
    with conn:
        conn.settimeout(60)
        session = client_hello(conn)
        if mode != STALL:
            conn.sendall(server_hello(mode, session))
        try:
            print("RECEIVED", rest(conn).hex() or "-", flush=True)
        except OSError:
            print("CLOSED", flush=True)
