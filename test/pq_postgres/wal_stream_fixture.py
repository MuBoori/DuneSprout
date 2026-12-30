"""Owned physical-standby controls for the uninstalled, slotless WAL relay."""
from contextlib import contextmanager
from functools import partial
import os
import re
import shutil
import socket
import struct
import subprocess
from time import monotonic, sleep

ROLE = "fw_wal_receiver"


def until(probe, description):
    deadline = monotonic() + 15
    while monotonic() < deadline:
        result = probe()
        if result:
            return result
        sleep(0.05)
    raise RuntimeError(description)


def streaming(work, env, pg, call, primary_sql, credentials, port, system, timeline, physical, *,
              reseed=False, scenario=None, observer=False, prepare_seed=None):
    primary = work / "db"
    standby = work / "standby"
    private = work / "standby-local"
    local_relay = work / "relay-local"
    private.mkdir(mode=0o700)
    local_relay.mkdir(mode=0o700)
    primary_sql("CREATE TABLE public.fw_wal_marker(id integer PRIMARY KEY, value text);"
                "INSERT INTO public.fw_wal_marker VALUES(1,'physical baseline')")
    with (primary / "postgresql.auto.conf").open("a") as output:
        output.write("wal_sender_timeout='4s'\nlog_min_messages=debug2\n")

    def cold_seed(standby, local_relay):
        # The fixture has no external tablespaces or background writers. Copy only
        # after a confirmed clean primary shutdown, with all PostgreSQL files local.
        call([pg / "pg_ctl", "-D", primary, "-m", "fast", "-w", "-t", "15", "stop"], timeout=20)
        if ((primary / "postmaster.pid").exists() or (primary / "pg_wal").is_symlink()
                or any((primary / "pg_tblspc").iterdir())):
            raise RuntimeError("Primary is not a closed, self-contained fixture")
        shutil.copytree(primary, standby, symlinks=True)
        configure_standby(standby, local_relay)
        call([pg / "pg_ctl", "-D", primary, "-l", "server.log", "-w", "-t", "20", "start"], timeout=25)

    def configure_standby(standby, local_relay):
        (standby / "standby.signal").touch(mode=0o600, exist_ok=False)
        hba = "local all fw_admin trust\n"
        if observer:
            hba += "local fw_wal_observer_db fw_wal_observer trust\n"
        (standby / "pg_hba.conf").write_text(hba)
        (standby / "postgresql.auto.conf").write_text("\n".join((
            "listen_addresses=''", f"unix_socket_directories='{private}'", "unix_socket_permissions=0700",
            "fsync=on", "hot_standby=on", "hot_standby_feedback=off", "ssl=off",
            "wal_receiver_status_interval=1", "wal_receiver_timeout=10000",
            f"primary_conninfo='host={local_relay} port=5432 user={ROLE} sslmode=disable "
            "gssencmode=disable min_protocol_version=3.0 max_protocol_version=3.0 "
            "application_name=framework_wal_receiver'",
        )) + "\n")

    if prepare_seed is None:
        cold_seed(standby, local_relay)
    else:
        prepare_seed(standby)
        configure_standby(standby, local_relay)
    (credentials / "endpoint.port").write_bytes(struct.pack("!H", port))

    def standby_sql(statement):
        result = subprocess.run([pg / "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", private,
                                 "-U", "fw_admin", "-d", "postgres", "-c", statement],
                                env=env, cwd=work, capture_output=True, text=True, timeout=5)
        return result.stdout.strip() if result.returncode == 0 else None

    def receiver_pid():
        postmaster = (standby / "postmaster.pid").read_text().splitlines()[0]
        if not postmaster.isdecimal():
            raise RuntimeError("Invalid standby postmaster identity")
        result = subprocess.run(["pgrep", "-P", postmaster, "-f", "walreceiver"],
                                env=env, cwd=work, capture_output=True, text=True, timeout=5)
        children = result.stdout.split()
        if result.returncode == 0 and len(children) == 1 and children[0].isdecimal():
            return children[0]
        return None

    def sent_replayed(lsn):
        return standby_sql(f"""SELECT pg_is_in_recovery()
            AND pg_last_wal_receive_lsn() >= '{lsn}'::pg_lsn
            AND pg_last_wal_replay_lsn() >= '{lsn}'::pg_lsn""") == "t"

    def committed(marker, value):
        primary_sql(f"INSERT INTO public.fw_wal_marker VALUES({marker},'{value}')")
        fence = primary_sql("SELECT pg_current_wal_flush_lsn()")
        if not re.fullmatch(r"[0-9A-F]{1,8}/[0-9A-F]{1,8}", fence):
            raise RuntimeError("Unexpected primary WAL fence")
        return fence

    def replication_empty():
        return primary_sql(f"SELECT count(*) FROM pg_stat_replication WHERE usename='{ROLE}'") == "0"

    def active_replication():
        pid = primary_sql(f"""SELECT r.pid FROM pg_stat_replication r JOIN pg_stat_ssl s USING(pid)
          WHERE r.usename='{ROLE}' AND r.state='streaming' AND s.ssl
            AND s.version='TLSv1.3' AND s.cipher='TLS_AES_256_GCM_SHA384'""")
        count = primary_sql(f"SELECT count(*) FROM pg_stat_replication WHERE usename='{ROLE}'")
        receiver_timeline = standby_sql("SELECT received_tli FROM pg_stat_wal_receiver")
        return pid if pid.isdecimal() and count == "1" and receiver_timeline == timeline else None

    if scenario is not None:
        return scenario(work, env, pg, call, primary_sql, credentials, port, system, timeline,
                        standby, local_relay, standby_sql, active_replication, sent_replayed,
                        committed, replication_empty)

    def recv_ready(connection):
        with connection.makefile("rb") as wire:
            for _ in range(64):
                header = wire.read(5)
                if len(header) != 5:
                    break
                tag, size = struct.unpack("!cI", header)
                if not 4 <= size <= 32772 or len(wire.read(size - 4)) != size - 4:
                    break
                if tag == b"Z" and size == 5:
                    return
        raise RuntimeError("Readiness handshake did not finish")

    @contextmanager
    def admitted_relay(*, slow_receiver=False):
        local, connection = socket.socketpair()
        with local, connection:
            if slow_receiver:
                connection.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
                local.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
            local.settimeout(5)
            child = subprocess.Popen(
                [work / "wal-stream", credentials, str(port), system, timeline, str(os.getpid())],
                cwd=work, env=env, stdin=connection, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
            connection.close()
            try:
                local.sendall(physical)
                recv_ready(local)
                local.sendall(query("IDENTIFY_SYSTEM"))
                recv_ready(local)
                yield local, child
            finally:
                if child.poll() is None:
                    child.kill()
                    child.communicate(timeout=5)

    def query(command):
        body = command.encode("ascii") + b"\0"
        return struct.pack("!cI", b"Q", len(body) + 4) + body

    def refused(child, expected):
        _, events = child.communicate(timeout=5)
        if child.returncode != 4 or events != expected:
            raise RuntimeError(f"Unexpected relay refusal: {events!r}")

    def reject_start(invalid):
        with admitted_relay() as (local, child):
            local.sendall(invalid)
            refused(child, b"stream_start_request_refused\n")
        until(replication_empty, "A refused start request left a WAL sender")

    reject_start(struct.pack("!cI", b"Q", 133))
    unexpected_timeline = "0" if timeline != "0" else "1"
    reject_start(query(f"START_REPLICATION 0/1 TIMELINE {unexpected_timeline}"))

    def feedback(lsn):
        return struct.pack("!cIcQQQQB", b"d", 38, b"r", lsn, lsn, lsn, 0, 0)

    def reject_feedback(use_budget, *, slow_receiver=False):
        start = primary_sql("SELECT pg_current_wal_flush_lsn()")
        if not re.fullmatch(r"[0-9A-F]{1,8}/[0-9A-F]{1,8}", start):
            raise RuntimeError("Unexpected primary WAL fence")
        with admitted_relay(slow_receiver=slow_receiver) as (local, child):
            local.sendall(query(f"START_REPLICATION {start} TIMELINE {timeline}"))
            with local.makefile("rb") as wire:
                if wire.read(8) != b"W\0\0\0\x07\0\0\0":
                    raise RuntimeError("Feedback control did not enter CopyBoth")
            if use_budget:
                # 420 valid 39-byte wire frames total 16,380 bytes. Observe
                # the final allowed message on PostgreSQL before sending 421.
                final = 5 if slow_receiver else 2
                seen = f"write 0/{final:08X} flush 0/{final:08X} apply 0/{final:08X}"
                local.sendall(feedback(1) * 419 + feedback(final))
                def primary_observed_final_feedback():
                    if child.poll() is not None:
                        refused(child, b"unexpected early closure")
                    return seen in (
                        work / "server.log").read_text()
                until(primary_observed_final_feedback, "The final admitted feedback did not reach PostgreSQL")
                # Stay idle across the 4-second sender timeout's halfway
                # keepalive before sending the over-budget frame.
                if slow_receiver:
                    # Generate more WAL than the local socket can absorb while
                    # the receiver continues sending feedback without reading.
                    primary_sql("""CREATE TABLE public.fw_slow_receiver AS
                        SELECT g, decode(repeat(md5(g::text), 64), 'hex') AS payload
                        FROM generate_series(1, 2048) g""")
                    until(lambda: len(local.recv(4096, socket.MSG_PEEK)) == 4096,
                          "Slow receiver did not accumulate unread WAL")
                sleep(2.25)
                local.sendall(feedback(final + 1))

            else:
                # Supply the over-limit frame header alone. Any relay waiting
                # for its payload would fail the five-second refusal deadline.
                local.sendall(struct.pack("!cI", b"d", 39))
            reason = b"budget" if use_budget else b"local_frame"
            refused(child, b"stream_started\ncopy_refused_" + reason + b"\n")
        until(replication_empty, "Feedback refusal left a WAL sender")
        forbidden = 6 if slow_receiver else 3
        if f"write 0/{forbidden:08X} flush 0/{forbidden:08X} apply 0/{forbidden:08X}" in (work / "server.log").read_text():
            raise RuntimeError("Over-budget feedback reached the primary")

    reject_feedback(use_budget=False)
    reject_feedback(use_budget=True, slow_receiver=True)
    reject_feedback(use_budget=True)

    def reject_sender_over_budget():
        start = primary_sql("SELECT pg_current_wal_flush_lsn()")
        if not re.fullmatch(r"[0-9A-F]{1,8}/[0-9A-F]{1,8}", start):
            raise RuntimeError("Unexpected primary WAL fence")
        # Materialize more than 16 MiB of logged, fixed-width fixture values.
        primary_sql("""CREATE TABLE public.fw_wal_bulk AS
            SELECT g, decode(repeat(md5(g::text), 64), 'hex') AS payload
            FROM generate_series(1, 20000) g""")
        wire_budget = 16 * 1024 * 1024
        max_frame = 5 + 25 + 128 * 1024
        with admitted_relay() as (local, child):
            local.sendall(query(f"START_REPLICATION {start} TIMELINE {timeline}"))
            with local.makefile("rb") as wire:
                if wire.read(8) != b"W\0\0\0\x07\0\0\0":
                    raise RuntimeError("Sender budget control did not enter CopyBoth")
                forwarded = 0
                for frame_count in range(1025):
                    header = wire.read(5)
                    if not header:
                        break
                    if len(header) != 5:
                        raise RuntimeError("Partial forwarded header")
                    tag, size = struct.unpack("!cI", header)
                    if tag != b"d" or not 5 <= size < max_frame:
                        raise RuntimeError("Unexpected forwarded stream frame")
                    forwarded += size + 1
                    if forwarded > wire_budget or len(wire.read(size - 4)) != size - 4:
                        raise RuntimeError("Over-budget forwarding or partial forwarded body")
                if frame_count >= 1024 or forwarded <= wire_budget - max_frame:
                    raise RuntimeError("Sender refusal occurred before reaching the byte budget")
            refused(child, b"stream_started\ncopy_refused_budget\n")
        until(replication_empty, "Sender budget refusal left a WAL sender")

    @contextmanager
    def receiver_relay(listener, label, expected_timeline, match_peer=True):
        connection, _ = listener.accept()
        with connection, (work / (label + ".events")).open("w") as events:
            owner = until(receiver_pid, "No unique WAL receiver child for the owned standby")
            with subprocess.Popen([work / "wal-stream", credentials, str(port), system,
                                   expected_timeline, owner if match_peer else str(os.getpid())], cwd=work, env=env, stdin=connection,
                                  stdout=subprocess.DEVNULL, stderr=events) as child:
                connection.close()
                try:
                    yield child
                finally:
                    if child.poll() is None:
                        child.terminate()
                    try:
                        child.wait(timeout=6)
                    except subprocess.TimeoutExpired:
                        child.kill()
                        child.wait(timeout=6)

    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
        listener.bind(str(local_relay / ".s.PGSQL.5432"))
        listener.listen(1)
        listener.settimeout(15)

        relay = partial(receiver_relay, listener)
        try:
            call([pg / "pg_ctl", "-D", standby, "-l", "standby.log", "-W", "start"], timeout=10)
            with relay("denied-peer", timeline, match_peer=False) as child:
                if child.wait(timeout=12) != 2 or (work / "denied-peer.events").read_text():
                    raise RuntimeError("Incorrect local peer did not fail before startup")
            if not replication_empty():
                raise RuntimeError("An unapproved local peer reached the WAL sender")
            with relay("denied-timeline", unexpected_timeline) as child:
                if child.wait(timeout=12) != 4 or (work / "denied-timeline.events").read_text() != "stream_identity_refused\n":
                    raise RuntimeError("Wrong timeline did not fail before CopyBoth")
            if not replication_empty():
                raise RuntimeError("A refused timeline began streaming")

            with relay("initial-stream", timeline) as child:
                def started():
                    if child.poll() is not None:
                        detail = (work / "initial-stream.events").read_text().strip()
                        raise RuntimeError(f"Initial relay terminated: {detail}")
                    return active_replication()
                initial_pid = until(started, "No initial authenticated stream")
                first = committed(2, "before reconnect")
                until(lambda: sent_replayed(first), "Initial marker WAL was not received and replayed")
                if standby_sql("SELECT value FROM public.fw_wal_marker WHERE id=2") != "before reconnect":
                    raise RuntimeError("Initial committed marker did not reach the standby")
            until(replication_empty, "The interrupted stream did not close")
            second = committed(3, "after reconnect")
            if standby_sql("SELECT count(*) FROM public.fw_wal_marker WHERE id=3") != "0":
                raise RuntimeError("Standby saw marker before an authorized reconnect")
            with relay("replacement-stream", timeline):
                replacement_pid = until(active_replication, "No replacement authenticated stream")
                if replacement_pid == initial_pid:
                    raise RuntimeError("Replacement did not establish a fresh WAL sender")
                until(lambda: sent_replayed(second), "Replacement stream did not receive and replay the WAL fence")
                if standby_sql("SELECT id || ':' || value FROM public.fw_wal_marker ORDER BY id") != (
                        "1:physical baseline\n2:before reconnect\n3:after reconnect"):
                    raise RuntimeError("Replayed marker content disagreed with the owned primary")
            for label in ("initial-stream", "replacement-stream"):
                if (work / (label + ".events")).read_text() != "stream_started\n":
                    raise RuntimeError("Missing bounded CopyBoth observation")
            until(replication_empty, "The replacement stream did not close")
            reject_sender_over_budget()
            print("CopyBoth limits refused oversized feedback and both directional byte budgets.", flush=True)
            print("Two authorized CopyBoth connections carried committed markers across a forced reconnect; "
                  "the owned standby observed both receive and replay fences.", flush=True)
            from wal_retention_fixture import check_retention_gap
            check_retention_gap(work, primary_sql, standby_sql, committed, relay, timeline, replication_empty, until)
        finally:
            if (standby / "postmaster.pid").exists():
                call([pg / "pg_ctl", "-D", standby, "-m", "fast", "-w", "-t", "15", "stop"], timeout=20)

    if reseed:
        # Preserve the stopped stale data directory. Use a fresh listener so
        # queued connections from the old receiver cannot reach the new one.
        standby = work / "reseeded-standby"
        local_relay = work / "reseed-relay"
        local_relay.mkdir(mode=0o700)
        cold_seed(standby, local_relay)
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
            listener.bind(str(local_relay / ".s.PGSQL.5432"))
            listener.listen(1)
            listener.settimeout(15)
            try:
                call([pg / "pg_ctl", "-D", standby, "-l", "reseeded.log", "-W", "start"], timeout=10)
                with receiver_relay(listener, "fresh-seed", timeline):
                    until(active_replication, "Fresh seed did not establish the pinned WAL stream")
                    if standby_sql("SELECT value FROM public.fw_wal_marker WHERE id=4") != "beyond retention":
                        raise RuntimeError("Fresh seed did not contain the previously unreachable row")
                    fence = committed(5, "written after fresh seed")
                    until(lambda: sent_replayed(fence), "Fresh seed did not replay a subsequent commit")
                    if standby_sql("SELECT value FROM public.fw_wal_marker WHERE id=5") != "written after fresh seed":
                        raise RuntimeError("Post-seed streamed row differs from its committed value")
                until(replication_empty, "Fresh seed stream did not shut down")
                print("An explicitly requested fresh cold seed recovered the missing row and replayed "
                      "a subsequent commit on the pinned timeline.", flush=True)
            finally:
                if (standby / "postmaster.pid").exists():
                    call([pg / "pg_ctl", "-D", standby, "-m", "fast", "-w", "-t", "15", "stop"], timeout=20)
