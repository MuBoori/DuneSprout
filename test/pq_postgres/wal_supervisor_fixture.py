"""Real disposable primary/standby supervision controls."""
import socket
import subprocess
from threading import Event
from time import monotonic, sleep

from wal_stream_fixture import ROLE, until
from wal_supervisor import Receiver, Supervisor


def exercise(work, env, pg, call, primary_sql, credentials, port, system, timeline,
             standby, local_relay, standby_sql, active_replication, sent_replayed,
             committed, replication_empty):
    endpoint = local_relay / ".s.PGSQL.5432"
    relay = (work / "wal-supervised", credentials, str(port), system, timeline)
    identify = Receiver(standby, env)
    supervisor = Supervisor(endpoint, relay, identify, env)
    log = work / "server.log"

    def tcp_receipt_since(offset):
        with log.open("rb") as source:
            source.seek(offset)
            received = source.read(65537)
        if len(received) > 65536:
            raise RuntimeError("Primary receipt observation exceeded its bound")
        return b"connection received: host=127.0.0.1" in received

    def terminate(sender):
        if not sender.isdecimal():
            raise RuntimeError("Unexpected sender identity")
        if primary_sql(f"SELECT pg_terminate_backend({sender}, 5000)") != "t":
            raise RuntimeError("WAL sender termination unconfirmed")

    def stop_standby():
        if (standby / "postmaster.pid").exists():
            call([pg / "pg_ctl", "-D", standby, "-m", "fast", "-w", "-t", "15", "stop"], timeout=20)

    try:
        with supervisor.own():
            # No standby exists yet. A same-UID connector cannot supply its
            # own peer identity or start a relay.
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as foreign:
                foreign.settimeout(5)
                foreign.connect(str(endpoint))
                if foreign.recv(1):
                    raise RuntimeError("Unidentified local connector received protocol data")
            refusal = until(lambda: supervisor.snapshot()[0][3],
                            "Unidentified local connector did not settle")
            if refusal != "receiver_refused" or not replication_empty():
                raise RuntimeError("Unidentified local connector reached the WAL endpoint")

            first_offset = log.stat().st_size
            call([pg / "pg_ctl", "-D", standby, "-l", "standby.log", "-W", "start"], timeout=10)
            first_pid = until(active_replication, "Supervisor did not admit the owned receiver")
            if not tcp_receipt_since(first_offset):
                raise RuntimeError("Primary TCP receipt observation did not identify the verified sender")
            first = committed(2, "before upstream loss")
            until(lambda: sent_replayed(first), "Initial marker did not replay")
            terminate(first_pid)

            def replacement():
                pid = active_replication()
                return pid if pid and pid != first_pid else None

            second_pid = until(replacement, "No fresh WAL sender after upstream loss")
            second = committed(3, "after supervised reconnect")
            until(lambda: sent_replayed(second), "Replacement marker did not replay")
            if standby_sql("SELECT id || ':' || value FROM public.fw_wal_marker ORDER BY id") != (
                    "1:physical baseline\n2:before upstream loss\n3:after supervised reconnect"):
                raise RuntimeError("Replayed contents changed during reconnect")

            primary_sql(f"ALTER ROLE {ROLE} NOREPLICATION")
            terminate(second_pid)
            blocked = committed(4, "must not replay during exhaustion")
            if not supervisor.finished.wait(30) or supervisor.outcome != "exhausted":
                raise RuntimeError("Upstream refusal did not exhaust the fixed retry budget")
            attempts = supervisor.snapshot()
            if (len(attempts) != supervisor.max_attempts or attempts[0][1] is not None or
                    any(receiver is None for _, receiver, _, _ in attempts[1:]) or
                    [outcome for _, _, _, outcome in attempts[-2:]] != ["relay_refused", "relay_refused"]):
                raise RuntimeError("Unexpected retry/refusal accounting")
            delay = supervisor.first_backoff
            for previous, following in zip(attempts, attempts[1:]):
                if following[0] - previous[2] < delay:
                    raise RuntimeError("Retry bypassed bounded backoff")
                delay = min(2 * delay, supervisor.max_backoff)
            below_fence = standby_sql(
                f"SELECT pg_last_wal_receive_lsn() < '{blocked}'::pg_lsn"
            ) == "t"
            if (not replication_empty() or not below_fence or
                    standby_sql("SELECT count(*) FROM public.fw_wal_marker WHERE id=4") != "0"):
                raise RuntimeError("Rejected upstream unexpectedly delivered WAL")

        if endpoint.exists():
            raise RuntimeError("Exhausted supervisor left its socket behind")
        primary_sql(f"ALTER ROLE {ROLE} REPLICATION")
        with Supervisor(endpoint, relay, identify, env).own() as resumed:
            shutdown_pid = until(active_replication, "New supervised lifetime did not connect")
            if shutdown_pid in (first_pid, second_pid):
                raise RuntimeError("Expected a new sender for shutdown control")
            until(lambda: sent_replayed(blocked), "New authorized lifetime did not replay retained WAL")
        if resumed.outcome != "stopped" or endpoint.exists():
            raise RuntimeError("Explicit stop did not cleanly remove the listener")
        until(replication_empty, "Explicit stop left a WAL sender running")

        identified = Event()
        def pause_before_launch():
            receiver = identify()
            if receiver is None:
                return None
            identified.set()
            if not cancel_launch.stopping.wait(5):
                raise RuntimeError("Test did not close admission")
            return receiver

        cancel_launch = Supervisor(endpoint, relay, pause_before_launch, env)
        with cancel_launch.own():
            if not identified.wait(12):
                raise RuntimeError("No owned receiver reached the launch boundary")
        (_,receiver,_,outcome), = cancel_launch.snapshot()
        if receiver is not None or outcome != "closed" or endpoint.exists() or not replication_empty():
            raise RuntimeError("Cancellation before launch admitted an upstream relay")

        def delayed_launch(mode):
            arrived = Event()
            launched = []
            offset = log.stat().st_size
            lifetime_start = monotonic()

            def spawn(*args, **settings):
                arrived.set()
                if mode == "stop":
                    if not delayed.stopping.wait(8):
                        raise RuntimeError("Delayed launch did not observe stop")
                    sleep(2.1)
                else:
                    sleep(max(0, lifetime_start + delayed.lifetime + 0.3 - monotonic()))
                settings["stderr"] = subprocess.PIPE
                child = subprocess.Popen(*args, **settings)
                launched.append(child)
                return child

            delayed = Supervisor(endpoint, relay, identify, env, spawn=spawn)
            if mode == "deadline":
                delayed.lifetime = 12
            with delayed.own():
                if not arrived.wait(10):
                    raise RuntimeError("Real receiver did not reach delayed launch")
                if mode == "deadline" and not delayed.finished.wait(15):
                    raise RuntimeError("Delayed launch did not settle after deadline")
            (_,receiver,_,outcome), = delayed.snapshot()
            if (delayed.outcome != ("stopped" if mode == "stop" else "deadline") or
                    receiver is not None or outcome != "closed" or len(launched) != 1 or
                    launched[0].returncode != 2 or endpoint.exists() or not replication_empty()):
                raise RuntimeError("Late relay launch was not refused and reaped")
            _, diagnostic = launched[0].communicate(timeout=2)
            if diagnostic != b"supervision_grant_refused\n":
                raise RuntimeError("Late relay did not refuse the missing startup grant")
            if tcp_receipt_since(offset):
                raise RuntimeError("Late relay launch reached upstream TCP")

        delayed_launch("stop")
        delayed_launch("deadline")
        old_deadline = []
        expired_offset = log.stat().st_size

        def stale_deadline(command, **settings):
            child = subprocess.Popen([*command[:-1], "1"], **(settings | {"stderr": subprocess.PIPE}))
            old_deadline.append(child)
            return child

        expired = Supervisor(endpoint, relay, identify, env, spawn=stale_deadline)
        expired.max_attempts = 1
        with expired.own():
            def expired_refusal():
                attempts = expired.snapshot()
                return attempts[0] if attempts and attempts[0][3] is not None else None
            _, receiver, _, outcome = until(expired_refusal, "Relay did not check the grant deadline")
        if (receiver is None or outcome != "relay_refused" or len(old_deadline) != 1 or
                old_deadline[0].returncode != 2 or endpoint.exists() or not replication_empty()):
            raise RuntimeError("Expired grant did not refuse the relay")
        _, diagnostic = old_deadline[0].communicate(timeout=2)
        if diagnostic != b"supervision_deadline_refused\n" or tcp_receipt_since(expired_offset):
            raise RuntimeError("Expired grant reached upstream TCP")

        print("Supervised owned WAL replay reconnected after upstream termination, exhausted after role refusal, "
              "and refused and reaped delayed children after stop and deadline.", flush=True)
    finally:
        stop_standby()
