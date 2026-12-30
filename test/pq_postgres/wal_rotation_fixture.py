"""Owned durable PG19 WAL rotation checks at PostgreSQL's default segment size."""
import os
import re
import select
import signal
import socket
import struct
import subprocess
import sys
from time import CLOCK_MONOTONIC, clock_gettime_ns

from wal_stream_fixture import until

SEGMENT = 16 * 1024 * 1024
SOFT = 24 * 1024 * 1024
WIRE_CAP = 32 * 1024 * 1024
POSITION = rb"([0-9A-F]{1,8}/[0-9A-F]{1,8})"
START = re.compile(rb"received replication command: START_REPLICATION " + POSITION + rb" TIMELINE")
STATUS = re.compile(rb"write " + POSITION + rb" flush " + POSITION + rb" apply ")


def lsn(value):
    high, low = value.split(b"/" if isinstance(value, bytes) else "/")
    return (int(high, 16) << 32) | int(low, 16)


def exercise_rotation(running, expect, start, current_receiver, active, committed, replay,
                      primary_sql, standby_sql, empty, tcp_receipts, log, endpoint, standby_config,
                      native, work, primary_port, pack):
    if primary_sql("SHOW wal_segment_size") != "16MB":
        raise RuntimeError("Rotation qualification requires default WAL segments")
    primary_sql("ALTER SYSTEM SET log_replication_commands = 'on'")
    primary_sql("SELECT pg_reload_conf()")
    until(lambda: primary_sql("SHOW log_replication_commands") == "on",
          "Owned primary did not enable replication command evidence")
    primary_sql("CREATE TABLE public.fw_rotation_work (payload bytea)")
    mode = ("--listen-rotating", "2")

    def burst(rows=29000):
        primary_sql(f"""
            INSERT INTO public.fw_rotation_work
            SELECT decode(repeat(md5(g::text), 64), 'hex')
            FROM generate_series(1, {rows}) AS g
        """)

    with running({"retry_count": 0}, mode=mode) as child:
        log_offset = log.stat().st_size
        before_tcp = tcp_receipts()
        start()
        first = until(active, "Rotating listener did not establish the first sender")
        receiver = current_receiver()
        before = committed(10, "before planned rotation")
        until(lambda: replay(before), "Marker before rotation did not replay")
        def cross_boundary(index):
            start_lsn = lsn(START.findall(log.read_bytes()[log_offset:])[index])
            current = lsn(primary_sql("SELECT pg_current_wal_flush_lsn()"))
            burst(max(1000, (start_lsn + SOFT + 3 * 1024 * 1024 - current) // 1050))

        cross_boundary(0)

        def fresh_sender():
            if child.poll() is not None:
                _, error = child.communicate(timeout=2)
                raise RuntimeError(f"Rotation terminated before reconnect: {error!r}")
            pid = active()
            return pid if pid and pid != first else None

        second = until(fresh_sender, "Acknowledged rotation did not establish a fresh sender")
        if current_receiver() == receiver:
            raise RuntimeError("Rotation did not use a fresh receiver")
        cross_boundary(1)

        def third_sender():
            if child.poll() is not None:
                _, error = child.communicate(timeout=2)
                raise RuntimeError(f"Rotation terminated before third stream: {error!r}")
            pid = active()
            return pid if pid and pid not in (first, second) else None

        until(third_sender, "Second acknowledged rotation did not establish a new sender")
        current = lsn(primary_sql("SELECT pg_current_wal_flush_lsn()"))
        gap = lsn(before) + WIRE_CAP + 2 * 1024 * 1024 - current
        if gap > 0:
            burst(gap // 1024)
        after = committed(11, "after planned rotation")
        until(lambda: replay(after), "Committed marker did not replay after reconnect")
        replayed_markers = standby_sql(
            "SELECT string_agg(value, ',' ORDER BY id) FROM public.fw_wal_marker WHERE id IN (10,11)"
        )
        if replayed_markers != "before planned rotation,after planned rotation":
            raise RuntimeError("Standby returned different committed rotation markers")
        if lsn(after) - lsn(before) <= WIRE_CAP:
            raise RuntimeError(f"Unique replay fell short of the rotating cap: {lsn(after) - lsn(before)} bytes")
        started = list(START.finditer(log.read_bytes()[log_offset:]))
        if len(started) != 3:
            raise RuntimeError("Expected exactly three admitted START_REPLICATION positions")
        first_start, second_start, third_start = [lsn(record[1]) for record in started]
        if second_start - first_start < SEGMENT or third_start - second_start < SEGMENT or third_start % SEGMENT or second_start % SEGMENT:
            raise RuntimeError("Replacement start did not cross a default segment")
        transcript = log.read_bytes()[log_offset:]
        for previous, replacement, before_start, next_start in zip(
            started, started[1:], (first_start, second_start), (second_start, third_start)
        ):
            feedback = STATUS.findall(transcript[previous.end():replacement.start()])
            if not feedback:
                raise RuntimeError("Primary did not record the departing receiver's feedback")
            write, flush = feedback[-1]
            boundary = lsn(flush)
            if (write != flush or not before_start + SOFT <= boundary < before_start + SOFT + 128 * 1024
                    or not next_start <= boundary < next_start + SEGMENT):
                raise RuntimeError("Primary did not observe exact durable feedback at the departing boundary")
        cross_boundary(2)
        expect(child, 4, "rotation_exhausted")
        until(empty, "Exhausted rotation left an upstream sender")
        if endpoint.exists() or tcp_receipts() != before_tcp + 3:
            raise RuntimeError("Exhausted rotation admitted another session or left the socket")
        print(f"Installed rotation replay advanced {lsn(after) - lsn(before)} unique WAL bytes. "
              f"Replacement advanced {second_start - first_start} aligned bytes; finite budget exhausted.", flush=True)

    from wal_listener_outcomes import abrupt_sender_loss
    abrupt_sender_loss(running=lambda: running(mode=mode), expect=expect, start_standby=start,
                       active_replication=active, primary_sql=primary_sql, replication_empty=empty,
                       tcp_receipts=tcp_receipts, endpoint=endpoint)
    print("Abrupt sender loss remains terminal with an unused planned rotation.", flush=True)

    original = standby_config.read_text()
    try:
        for settings in ("fsync=off", "wal_receiver_status_interval=0"):
            standby_config.write_text(original + settings + "\n")
            before = tcp_receipts()
            with running(mode=mode) as child:
                start()
                expect(child, 1, "observer_binding_missing")
            if tcp_receipts() != before or endpoint.exists() or not empty():
                raise RuntimeError("Unqualified standby settings reached upstream TCP")
    finally:
        standby_config.write_text(original)
    print("Rotation refused disabled fsync and status feedback before TCP.", flush=True)

    prior = lsn(primary_sql("SELECT pg_current_wal_flush_lsn()"))
    burst()
    start_lsn = prior - prior % SEGMENT
    for wrong_start in (start_lsn - SEGMENT, start_lsn + SEGMENT):
        if wrong_start <= 0 or wrong_start >= lsn(primary_sql("SELECT pg_current_wal_flush_lsn()")):
            raise RuntimeError("Defensive control requires two otherwise valid aligned starts")
        start_count = len(START.findall(log.read_bytes()))
        controlled_receiver(*native, wrong_start, pinned=start_lsn)
        if len(START.findall(log.read_bytes())) != start_count:
            raise RuntimeError("Receiver escaped the exact resume pin")
    print("Earlier and later aligned requests were refused before START_REPLICATION.", flush=True)

    controlled_receiver(*native, start_lsn)
    until(empty, "A receiver which withheld durable feedback left a sender")
    print("Withheld durable feedback expired in CopyBoth without rotation.", flush=True)


    # Bind a fresh physical-purpose bundle to a transparent, owned loopback
    # TCP relay. It never terminates TLS. Aborting its downstream TCP socket
    # makes the transport loss observable even behind queued WAL.
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        path = work / "rotation-drain.bundle"
        digest = pack(path, listener.getsockname()[1])
        relay, _, _, system, timeline, env = native
        proxy = subprocess.Popen(
            [sys.executable, "-B", __file__, str(listener.fileno()), str(primary_port)],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
            pass_fds=(listener.fileno(),), env=env)

        def reset_tcp():
            if proxy.poll() is not None:
                raise RuntimeError("Owned drain fault proxy ended before the reset")
            proxy.kill()
            proxy.communicate(timeout=2)

        try:
            controlled_receiver(relay, path, digest, system, timeline, env, start_lsn,
                                terminate=reset_tcp)
        finally:
            if proxy.poll() is None:
                reset_tcp()
            proxy.stderr.close()
    until(empty, "Drain loss left an upstream sender")
    print("Observable upstream reset during drain refused rotation despite exact feedback.", flush=True)


def controlled_receiver(relay, bundle, digest, system, timeline, env, start, *, pinned=None, terminate=None):
    # Only the fixture simulates feedback withholding. The native binary
    # independently checks this local process's kernel PID as usual.
    from wal_qualify import FIXED, ROLE, startup

    def point(lsn, width=1):
        return f"{lsn >> 32:0{width}X}/{lsn & 0xffffffff:0{width}X}"

    def query(sock, command):
        data = command.encode("ascii") + b"\0"
        sock.sendall(struct.pack("!cI", b"Q", len(data) + 4) + data)

    def frame(wire):
        header = wire.read(5)
        if not header:
            return None, b""
        tag, size = struct.unpack("!cI", header)
        if not 4 <= size <= 131105:
            raise RuntimeError("Unexpected rotation fixture frame size")
        body = wire.read(size - 4)
        if len(body) != size - 4:
            raise RuntimeError("Truncated rotation fixture frame")
        return tag, body

    def ready(wire):
        for _ in range(64):
            tag, body = frame(wire)
            if (tag, body) == (b"Z", b"I"):
                return
            if tag is None:
                break
        raise RuntimeError("Controlled receiver did not reach ReadyForQuery")

    launch, release_launch = os.pipe()
    identity, release_identity = os.pipe()
    try:
        local, transferred = socket.socketpair()
        with local, transferred:
            local.settimeout(10)
            child = subprocess.Popen(
                [relay, bundle, digest, system, timeline, ROLE, str(os.getpid()),
                 str(launch), str(clock_gettime_ns(CLOCK_MONOTONIC) + 8_000_000_000),
                 "7", str(identity), "rotate", "=" + point(pinned, 8) if pinned is not None else "-"], env=env, stdin=transferred,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, pass_fds=(launch, identity))
            transferred.close()
            try:
                os.write(release_launch, b"\1")
                local.sendall(startup([*FIXED, ("replication", "true")]))
                report = child.stdout.readline(34)
                if report != f"{system} {timeline}\n".encode():
                    raise RuntimeError("Controlled receiver did not authenticate physical identity")
                os.write(release_identity, b"\1")
                with local.makefile("rb") as wire:
                    ready(wire)
                    query(local, "IDENTIFY_SYSTEM")
                    ready(wire)
                    query(local, f"START_REPLICATION {point(start)} TIMELINE {timeline}")
                    first_frame = frame(wire)
                    if pinned is not None:
                        _, error = child.communicate(timeout=5)
                        if (first_frame, child.returncode, error) != (
                            (None, b""), 4, b"stream_start_request_refused\n"
                        ):
                            raise RuntimeError("Controlled receiver escaped the restart fence")
                        return
                    if first_frame != (b"W", b"\0\0\0"):
                        raise RuntimeError("Controlled receiver failed to enter CopyBoth")
                    delivered = 0
                    for _ in range(4096):
                        tag, body = frame(wire)
                        if tag is None:
                            break
                        if tag == b"d" and body.startswith(b"w"):
                            delivered += len(body) - 25
                            if delivered >= SOFT and terminate is not None:
                                terminate()
                                # The fixture can now offer exact feedback. A closing
                                # upstream must never turn it into a planned reconnect.
                                end = start + delivered
                                feedback = struct.pack("!cIcQQQQB", b"d", 38, b"r", end, end, end, 0, 0)
                                try:
                                    local.sendall(feedback)
                                except (BrokenPipeError, ConnectionResetError):
                                    pass
                                break
                    _, error = child.communicate(timeout=5)
                    if not SOFT <= delivered < SOFT + 128 * 1024:
                        raise RuntimeError("Controlled receiver did not reach the acknowledged-rotation boundary")
                    if terminate is None:
                        if child.returncode != -signal.SIGALRM or b"stream_rotation_ready" in error:
                            raise RuntimeError(f"Withheld feedback did not expire at the drain deadline: {error!r}")
                    elif child.returncode != 4 or error not in (
                        b"stream_started\ncopy_refused_closed\n",
                        b"stream_started\ncopy_refused_send_status\n",
                    ):
                        raise RuntimeError(f"Upstream termination did not refuse the rotation: {child.returncode}, {error!r}")
            finally:
                if child.poll() is None:
                    child.kill()
                    child.communicate(timeout=5)
    finally:
        for fd in (launch, release_launch, identity, release_identity):
            os.close(fd)


def controlled_tcp_forward(listener_fd, primary_port):
    with socket.socket(fileno=listener_fd) as listener:
        listener.settimeout(8)
        endpoint, _ = listener.accept()
        with endpoint, socket.create_connection(("127.0.0.1", primary_port), timeout=8) as primary:
            endpoint.settimeout(8)
            for connection in (endpoint, primary):
                connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            while True:
                readable, _, _ = select.select((endpoint, primary), (), (), 8)
                if not readable:
                    return
                for source in readable:
                    data = source.recv(16384)
                    if not data:
                        return
                    destination = primary if source is endpoint else endpoint
                    destination.sendall(data)


if __name__ == "__main__":
    controlled_tcp_forward(int(sys.argv[1]), int(sys.argv[2]))
